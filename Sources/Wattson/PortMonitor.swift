import Foundation
import IOKit

/// One fixed voltage/current pair a source advertises.
struct PowerOption: Identifiable, Hashable {
    let id = UUID()
    let milliamps: Double
    let milliwatts: Double

    var volts: Double { milliamps > 0 ? milliwatts / milliamps : 0 }
    var amps: Double { milliamps / 1000 }
    var watts: Double { milliwatts / 1000 }
}

/// What a USB-PD endpoint reports in its Discover Identity response.
///
/// The chip is interrogated during PD negotiation — a cable with a free end is
/// never asked, so this is nil until something at the far end gives the Mac a
/// reason to talk to it.
///
/// This was long believed to be unreadable on `AppleHPM` machines. It is not:
/// the VDOs are published under the node's `Metadata` sub-dictionary, not at
/// the top level where every other property on the node lives, and they are
/// stored little-endian. Reading the wrong key returned nothing on every Mac,
/// which read exactly like the platform withholding the contents. Captures in
/// `probes/` carry populated VDOs going back to the first ones ever taken.
///
/// Where the node genuinely carries nothing — an empty `Metadata` is common
/// for a cable idling with nothing on its far end — `contentsWithheld` stays
/// true and nothing is claimed.
struct CableEMarker: Hashable {
    /// PD revision of the responder: 1 = PD 2.0, 2 = PD 3.0, 3 = PD 3.1 or later.
    var specificationRevision: Int?
    var vendorID: Int?
    var productID: Int?
    /// 3 = passive cable, 4 = active cable, 6 = VCONN-powered device.
    var productType: Int?
    /// The platform's own words for `productType`, when it supplies them.
    var productTypeDescription: String?
    /// Raw Discover Identity VDOs, empty where the node carries none.
    var vdos: [UInt32] = []

    /// The Cable VDO is VDO[3] of the Discover Identity response — a fixed
    /// index, not the last element. Active cables answer with five or six
    /// VDOs, so reading the last one decoded Active Cable VDO 2 as if it were
    /// the Cable VDO and reported a 40 Gbps cable's ratings from the wrong
    /// bits entirely.
    private var cableVDO: UInt32? {
        guard vdos.count > 3, productType == 3 || productType == 4 else { return nil }
        return vdos[3]
    }

    /// Bits 2:0 of the Cable VDO, per Table 6.42 (passive) / 6.43 (active).
    ///
    /// Encoding 011 is the one that moved: it meant 20 Gbps under PD 3.0 and
    /// means 40 Gbps from PD 3.1 on, so the responder's own spec revision
    /// decides which of the two a cable is claiming.
    var usbSpeed: String? { speedClaim?.label }

    /// What the cable does as USB 3, which is one lane pair.
    var usbGbps: Double? { speedClaim?.usb3Gbps }

    /// The most the cable claims under any protocol, for comparing against a
    /// link that actually came up. A cable's two lane pairs carry USB 3 on one
    /// and USB4 across both, so these are different numbers on the same wires.
    var maximumGbps: Double? { speedClaim.map { max($0.usb3Gbps, $0.usb4Gbps ?? 0) } }

    /// One switch behind all three, so the label and the figures cannot drift.
    ///
    /// The speed field is not a single number, and reading it as one understated
    /// a cable on this desk. A Lenovo ThinkVision's bundled cable has "USB4
    /// 20Gbps 240W" printed on the jacket and encodes 010b, which this used to
    /// render as "USB 3.2 Gen 2 — 10 Gbps" flat.
    ///
    /// The wattage is what makes that safe to correct rather than merely
    /// suspicious. The same VDO's current and voltage fields decode to exactly
    /// the 240 W the jacket claims, so the decode is landing on the right bits;
    /// it is the meaning of one field that was half-read. And there is nowhere
    /// else for 20 Gbps to live: 001b is 5, 011b is 40 at this spec revision,
    /// and a cable marked 20 has to encode as something. 010b covering both USB
    /// 3.2 Gen2 on one lane pair and USB4 Gen2 across both is the only reading
    /// that leaves the encoding able to express the cable in your hand.
    ///
    /// Gated on the responder's own spec revision, the same way 011b already
    /// is: USB4 did not exist to be claimed under PD 3.0, so the second
    /// interpretation only applies from PD 3.1 on.
    ///
    /// Both figures are stated rather than one being picked. A cable that does
    /// 10 as USB 3 and 20 as USB4 is not a 10 Gbps cable and not a 20 Gbps
    /// cable; it is that cable, and saying either number alone is how this went
    /// wrong the first time.
    private var speedClaim: (label: String, usb3Gbps: Double, usb4Gbps: Double?)? {
        guard let vdo = cableVDO else { return nil }
        let knowsUSB4 = (specificationRevision ?? 0) >= 3
        switch vdo & 0b111 {
        case 0b000: return (String(localized: "USB 2.0 — 480 Mbps"), 0.48, nil)
        case 0b001: return (String(localized: "USB 3.2 Gen 1 — 5 Gbps"), 5, nil)
        case 0b010: return knowsUSB4
            ? (String(localized: "USB 3.2 Gen 2 — 10 Gbps, or 20 Gbps as USB4 Gen 2"), 10, 20)
            : (String(localized: "USB 3.2 Gen 2 — 10 Gbps"), 10, nil)
        case 0b011: return knowsUSB4
            ? (String(localized: "USB 3.2 Gen 2 — 10 Gbps, or 40 Gbps as USB4 Gen 3"), 10, 40)
            : (String(localized: "USB4 Gen 2×2 — 20 Gbps"), 20, nil)
        case 0b100: return (String(localized: "USB 3.2 Gen 2 — 10 Gbps, or 80 Gbps as USB4 Gen 4"), 10, 80)
        default: return nil
        }
    }

    /// Bits 6:5. Only 3 A and 5 A are defined; anything else is unstated.
    ///
    /// 00 is left unstated deliberately. The spec calls it invalid, but plain
    /// USB 2.0 charging cables emit it routinely as a "default", and there is
    /// nothing here to distinguish that from a cable lying about itself.
    var maxAmps: Double? {
        guard let vdo = cableVDO else { return nil }
        switch (vdo >> 5) & 0b11 {
        case 0b01: return 3
        case 0b10: return 5
        default: return nil
        }
    }

    /// Bits 10:9. Above 20 V is Extended Power Range.
    var maxVolts: Double? {
        guard let vdo = cableVDO else { return nil }
        switch (vdo >> 9) & 0b11 {
        case 0b00: return 20
        case 0b01: return 30
        case 0b10: return 40
        default: return 50
        }
    }

    /// The rating printed on the cable.
    ///
    /// The top voltage bucket is stated as 50 V but EPR itself stops at 48 V,
    /// so multiplying the bucket out gives 250 W for a cable whose jacket says
    /// 240 W. Use the range's real ceiling and the arithmetic matches the
    /// product.
    var maxWatts: Double? {
        guard let amps = maxAmps, let volts = maxVolts else { return nil }
        return amps * min(volts, 48)
    }

    /// Whose chip this is, when the ID is one the app carries a name for.
    ///
    /// Not the brand on the jacket, and the difference is not a nuance. A PD
    /// e-marker publishes the USB-IF vendor ID of the controller in the plug,
    /// and cable brands mostly do not hold one: the Baseus C-to-C on this desk
    /// answers with 0x2E99, which is Hynetek Semiconductor, a chip maker. There
    /// is no field anywhere in Discover Identity for the name on the cable.
    ///
    /// Falls back to the hex rather than to nothing: an unrecognised vendor ID
    /// is still a registered ID, and it is what someone would paste into a
    /// search. Nil only when the endpoint published no ID at all.
    var vendorName: String? {
        guard let vendorID else { return nil }
        return Scanner.vendorName(forID: vendorID) ?? String(format: "0x%04X", vendorID)
    }

    /// The USB-IF XID from the Cert Stat VDO, which is VDO[1]. Zero means the
    /// cable never went through certification — common, and not a fault.
    var certificationXID: UInt32? {
        guard vdos.count > 1, vdos[1] != 0 else { return nil }
        return vdos[1]
    }

    /// The chip answered, and published no vendor ID.
    ///
    /// Informational and nothing more. A zeroed e-marker is common on budget
    /// cables and does not mean the cable is bad: the short INIU C-to-C in
    /// `probes/` reports a vendor ID of zero and charges an iPhone at 100 W.
    /// Distinguished from a chip that published nothing at all, which is a
    /// different situation and gets no note.
    var hasZeroedVendorID: Bool { !vdos.isEmpty && vendorID == 0 }

    /// Nil when the responder never said which it is. Distinguishing that
    /// from "passive" matters: a node whose `Metadata` is empty published no
    /// product type at all, and reporting that as passive states something
    /// the hardware did not.
    var isActive: Bool? {
        guard let productType else { return nil }
        return productType == 4
    }

    /// Whether the responder said anything that identifies it.
    ///
    /// A spec revision alone does not count. Every one of these nodes carries
    /// one whether or not the endpoint answered, so treating it as identity
    /// would mean reporting a device on the far end of every cable, including
    /// the ones with nothing on the far end.
    var identifiesItself: Bool {
        vendorID != nil || productID != nil || productType != nil || !vdos.isEmpty
    }

    /// True when the node was found but carries nothing to decode.
    var contentsWithheld: Bool { vdos.isEmpty }
}

/// What the port controller's liquid-detection circuit reports.
///
/// Every USB-C port on an Apple silicon Mac has one: an `LDCM` node sitting
/// beside the port's other children, measuring the connector itself. macOS
/// surfaces this only as a system alert at the moment it fires, and nowhere at
/// all afterwards — so a machine that has silently disabled charging on a port
/// gives you nothing to look at.
///
/// Matched on `FeatureTypeDescription` rather than the node's class, which is
/// versioned (`AppleHPMLDCMType2` today). A future Type3 keeps working.
struct LiquidDetection: Hashable {
    /// The finding. False is a real answer here, not an absence.
    var detected = false
    /// The controller's own words for how it is being driven, e.g.
    /// "Hardware Controlled".
    var state: String?
    /// Whether the controller is allowed to act on a detection at all.
    var mitigationsEnabled = false
    /// Whether it is acting on one right now — this is what actually cuts a
    /// port's power and data.
    var mitigationsActive = false
    /// The user having told macOS to use the port anyway.
    var userOverride = false

    /// Worth saying out loud: liquid found, or the port being held down.
    var isNoteworthy: Bool { detected || mitigationsActive }

    var summary: String? {
        guard isNoteworthy else { return nil }
        if detected && mitigationsActive {
            return String(localized: "Liquid detected — this port is being held down")
        }
        if detected { return String(localized: "Liquid detected in this port") }
        return String(localized: "This port is being held down by liquid mitigation")
    }
}

/// One protocol riding inside a Thunderbolt link.
///
/// A Thunderbolt cable is not carrying "Thunderbolt" in any useful sense — it
/// is carrying a bundle of other protocols tunnelled through it, and which ones
/// are actually up is the difference between a dock that works and a dock whose
/// ethernet is dead. Nothing else on the Mac shows this: the port's own
/// `TransportsActive` lists CIO and stops there, because from the port's point
/// of view the tunnels are somebody else's business.
///
/// An Amazon Basics Thunderbolt 4 dock made the case for it. One cable, and
/// underneath it USB3 up, two DisplayPort streams up for two monitors, and PCIe
/// present but not running — which the panel summarised as the single word
/// "Thunderbolt".
struct PortTunnel: Hashable {
    /// "USB3", "DisplayPort", "PCIe", as the controller names it.
    let name: String
    /// Which stream of that protocol; two monitors give DisplayPort 0 and 1.
    let index: Int
    /// Established, as opposed to merely offered by the link.
    let isActive: Bool

    /// "DisplayPort 1" where there is more than one, "PCIe" where there is not.
    func label(amongIndices count: Int) -> String {
        count > 1 ? "\(name) \(index)" : name
    }
}

/// The state of one physical port on the Mac.
struct PortInfo: Identifiable, Hashable {
    /// Port numbers repeat across types — MagSafe is also port 1 — so the kind
    /// has to be carried alongside the number to identify a port.
    enum Kind: String {
        case usbC
        case magSafe
        case other
    }

    /// Stable across polls. PortMonitor rebuilds every PortInfo once a second,
    /// so a per-instance UUID would give SwiftUI a brand new identity each time
    /// and reset anything held per-card, like whether it is expanded.
    /// Falls back to the name so two ports that both report no number cannot
    /// collide — duplicate ids inside a ForEach misrender silently.
    var id: String { "\(kind.rawValue)-\(number.map(String.init) ?? name)" }
    /// English, always: it is compared, sorted on and exported.
    /// `localizedName` is for show.
    var name: String
    var localizedName: String { L10n.hardware(name) }
    var kind: Kind = .other
    /// Port number as AppleHPM reports it; unique only within a kind.
    var number: Int?
    var isConnected: Bool
    /// Measured power flowing out to whatever is attached.
    var outputVolts: Double?
    var outputAmps: Double?
    var outputWatts: Double?
    /// What the link is carrying right now.
    var transportsActive: [String] = []
    /// What the port itself is capable of.
    var transportsSupported: [String] = []
    var isActiveCable = false
    var isOpticalCable = false
    /// Lane assignments; a lane wired as 0 is not connected through the cable.
    var pins: [String: Int] = [:]
    var powerOptions: [PowerOption] = []
    var negotiated: PowerOption?
    /// Which mechanism actually won the power negotiation: "USB-PD", "TypeC",
    /// "Brick ID". A Type-C win means there was no PD handshake at all — the
    /// source is only advertising a current over the CC line, which is
    /// legitimate, caps at 15 W, and is worth saying out loud.
    var powerSourceKind: String?

    var hasPDContract: Bool { powerSourceKind == "USB-PD" }
    /// The cable's own chip, when the hardware has had reason to interrogate it.
    var emarker: CableEMarker?
    /// The far end's own account of itself, read at the SOP address — a
    /// charger, a dock, a phone. The same Discover Identity structure, so the
    /// cable-only readings on it guard themselves: they require a product type
    /// of passive or active cable, which nothing answering here reports.
    var partner: CableEMarker?
    /// How many times anything has been plugged into this port since the Mac
    /// started up. Counted by the port controller, so unlike Wattson's own log
    /// it covers the time Wattson was not running, but a restart sets it back.
    var connectionCount: Int?
    /// Which end of the data link this Mac is. "Host" almost always.
    var dataRole: String?
    /// True when a transport is carried inside USB4/Thunderbolt rather than
    /// running natively on its own wires.
    var isTunnelled = false
    /// What is actually riding inside the Thunderbolt link, where there is one.
    var tunnels: [PortTunnel] = []

    /// "USB3, DisplayPort 0, DisplayPort 1 (PCIe offered, not running)".
    ///
    /// The idle ones are named rather than dropped: a dock whose PCIe never
    /// comes up is the exact complaint this is here to answer, and a list that
    /// silently omits it looks like a link with nothing wrong.
    var tunnelSummary: String? {
        guard !tunnels.isEmpty else { return nil }
        var counts: [String: Int] = [:]
        for tunnel in tunnels { counts[tunnel.name, default: 0] += 1 }
        func label(_ tunnel: PortTunnel) -> String {
            tunnel.label(amongIndices: counts[tunnel.name] ?? 1)
        }
        let running = tunnels.filter(\.isActive).map(label)
        let idle = tunnels.filter { !$0.isActive }.map(label)
        if running.isEmpty { return idle.joined(separator: ", ") + " offered, none running" }
        var text = running.joined(separator: ", ")
        if !idle.isEmpty { text += " (\(idle.joined(separator: ", ")) offered, not running)" }
        return text
    }
    /// macOS's own accessory policy, when it has something to say. The panel is
    /// otherwise unable to explain a device that enumerates and then does
    /// nothing because Privacy & Security declined it.
    var restrictionState: String?
    var restrictionProfile: String?
    var isRestricted = false
    /// "Policy Authorized" once the user has allowed the accessory; "Not
    /// Required" for anything the policy does not cover.
    var authorization: String?
    /// Whether the CC line itself says something is in the socket.
    ///
    /// A second opinion on `isConnected`, which comes from the port
    /// controller's own `ConnectionActive`. CC is the pair of wires a plug
    /// physically shorts, so it is as close to "is there a cable in there" as
    /// this Mac can answer. Nil on a port that publishes no CC node.
    var ccActive: Bool?
    /// Where the accessory has got to in macOS's authentication handshake,
    /// which is a separate axis from `authorization`: authentication is the
    /// accessory proving what it is, authorisation is the policy deciding
    /// whether to let it in. "Idle" on everything that never starts one.
    var authentication: String?

    /// The CC line and the port controller disagree about whether anything is
    /// plugged in.
    ///
    /// Worth saying because the two are read from different places for
    /// different reasons, and there is no third opinion to break the tie — so
    /// this is reported as a disagreement rather than resolved into an answer.
    var occupancyDisagreement: Bool {
        guard let ccActive else { return false }
        return ccActive != isConnected
    }
    /// The port controller's own UUID, as its registry node publishes it and
    /// as the SMC repeats it in `D<n>UI`. The join key between the two; it says
    /// nothing about where the port is on the case.
    var controllerUUID: String?
    /// How the SMC describes whatever is on this port's rail, in its own words
    /// — "pd charger". Only carried while the port is occupied: the label is
    /// still there with nothing plugged in, the same way a parked lane keeps
    /// reporting its last assignment.
    var sourceDescription: String?
    /// The Thunderbolt controller fronting this port, when there is one.
    var thunderbolt: ThunderboltLink?
    /// The connector's own liquid-detection circuit. Nil on ports that have
    /// none, which is every MagSafe port.
    var liquid: LiquidDetection?
    /// How this port's two high-speed lanes are currently assigned.
    var phy: PhyLink?
    /// The display on the other end, set only when exactly one external
    /// display and exactly one DisplayPort-carrying port make the pairing
    /// unambiguous.
    var display: DisplayInfo?
    /// Every display the port controller says arrived on this port, named and
    /// with its own link rate. Unlike `display` above this needs no
    /// unambiguity rule: the controller states the port outright.
    var displayLinks: [DisplayLink] = []

    /// Active DisplayPort link capacity for this port.
    ///
    /// Prefers `IOPortTransportStateDisplayPort` (`displayLinks`), which
    /// reports the actual trained DisplayPort lane count (1, 2 or 4) for both
    /// native and tunnelled streams. Falls back to `AppleTypeCPhy`'s per-lane
    /// rate only when no transport state answered, without guessing a lane count.
    var displayLinkSummary: String? {
        let summaries = displayLinks.compactMap(\.bandwidthSummary)
        if summaries.count == 1 { return summaries[0] }
        if summaries.count > 1 {
            return displayLinks.compactMap { link -> String? in
                guard let bandwidth = link.bandwidthSummary else { return nil }
                return link.productName.map { "\($0): \(bandwidth)" } ?? bandwidth
            }.joined(separator: " · ")
        }
        return phy?.displaySummary
    }

    /// The picture is being compressed to fit the link it negotiated.
    ///
    /// Stated only from the one-way inference: a mode whose uncompressed floor
    /// exceeds the link's trained capacity (`LaneCount` × link rate), which is
    /// nonetheless being displayed, is being compressed. Nothing is ever said
    /// about a mode that appears to fit.
    var displayCompression: String? {
        let verdicts = displayLinks.compactMap(\.compressionVerdict)
        if !verdicts.isEmpty { return verdicts.joined(separator: " ") }
        // Fallback when a sole external monitor published no EDID serial, so
        // `joinModes` left `link.mode` nil even though both ends are unique.
        // Refuse conflicting non-zero serials (e.g. stale state mid-hotplug).
        guard displayLinks.count == 1,
              let gbps = displayLinks[0].linkGbps,
              let display,
              (displayLinks[0].serial ?? 0) == 0 || (display.serial ?? 0) == 0
        else { return nil }
        return display.compressionVerdict(linkGbps: gbps)
    }

    /// Everything on this connector is on USB 2.0 because the display took
    /// both high-speed lanes. Only worth saying when something is actually
    /// connected — an idle port's lanes are parked, not contended.
    var displayIsUsingAllLanes: Bool {
        isConnected && (phy?.takesAllLanesForDisplay ?? false)
    }

    /// What the Thunderbolt link actually came up at.
    ///
    /// Gated on the port reporting an active CIO transport, which is the
    /// app's existing evidence that Thunderbolt is genuinely running. The
    /// controller's own "current" figures are not that evidence: an empty port
    /// on this Mac reports a current speed code of 8 across one lane with
    /// nothing attached, so trusting them alone would put a 10 Gbps link on
    /// every unoccupied port.
    var thunderboltAchieved: String? {
        guard transportsActive.contains("CIO") else { return nil }
        return thunderbolt?.achievedLabel
    }

    /// What the cable's chip claims, and anything the port can say about it
    /// that the chip cannot contradict.
    ///
    /// Every entry is a fact rather than a verdict, and there is deliberately
    /// no overall rating. whatcable built a static-flag trust score first, ran
    /// it against a real cable corpus, and found the flags firing on genuine
    /// hardware — Apple's own cables among them — so they demoted every one of
    /// them to a note. The two cables in `probes/` say the same thing from a
    /// much smaller sample: one publishes a zeroed vendor ID and works fine.
    ///
    /// The reserved-bit tells whatcable also carries are deliberately not here.
    /// Two cables is not a corpus, both of them have clean reserved bits, and a
    /// flag that has never been tested against a cable that would trip it is a
    /// flag that has only ever been tested against false negatives.
    var cableNotes: [String] {
        Self.cableNotes(
            emarker: emarker,
            negotiatedWatts: negotiated?.watts,
            achievedGbps: transportsActive.contains("CIO") ? thunderbolt?.achievedGbps : nil
        )
    }

    /// Split from the port so captures replay through it.
    static func cableNotes(
        emarker: CableEMarker?, negotiatedWatts: Double?, achievedGbps: Double?
    ) -> [String] {
        guard let emarker, !emarker.contentsWithheld else { return [] }
        var notes: [String] = []

        // A fact about the ID, never a verdict on the cable. Certification is
        // voluntary, most cables skip it, and the absence of an XID says
        // nothing whatsoever about whether a cable is any good.
        if let xid = emarker.certificationXID {
            notes.append(String(format: String(localized: "Carries a USB-IF certification ID (XID 0x%04X)"), xid))
        }
        if emarker.hasZeroedVendorID {
            notes.append(String(localized: "The chip answered but published no vendor ID — common on budget cables"))
        }
        // Being run above its own declared rating. One-way: over the rating is
        // proof, at or under it proves nothing.
        if let watts = negotiatedWatts, let rating = emarker.maxWatts, watts > rating * 1.05 {
            notes.append(String(
                format: String(localized: "Carrying %.0f W over a cable its own chip rates at %.0f W"), watts, rating))
        }
        // Two readings disagreeing. Both are stated rather than one being
        // picked: an active cable under-declaring itself is a known shape, and
        // so is a chip claiming more than the cable can do.
        // Compared against the most the cable claims under any protocol: a
        // Thunderbolt link running at 20 Gbps over a cable that does 20 as USB4
        // is not a contradiction, and comparing it against the USB 3 figure
        // alone would report one.
        if let achieved = achievedGbps, let claimed = emarker.maximumGbps, achieved > claimed * 1.05 {
            notes.append(String(
                format: String(localized: "The link came up at %.0f Gbps; the chip claims %.0f Gbps"), achieved, claimed))
        }
        return notes
    }

    /// >3 A is only legal over a cable whose e-marker declares 5 A.
    var isFiveAmpRated: Bool {
        (negotiated?.milliamps ?? 0) > 3000
    }

    /// Whether anything is moving data, as opposed to only drawing power.
    var carriesData: Bool {
        !transportsActive.filter { $0 != "CC" }.isEmpty
    }

    /// The Mac is feeding this port, rather than being fed by it.
    var isSourcing: Bool { (outputWatts ?? 0) > 0.05 }

    /// What is on the far end, which is not always just a cable.
    ///
    /// Measured draw is consulted before the fall-through, because a headphone
    /// case charging off this Mac negotiates no contract and presents no data:
    /// it just takes default Type-C current and says nothing. Read from the
    /// contract alone that is indistinguishable from a bare cable, and the
    /// panel said "Cable only — nothing negotiated" over a port measurably
    /// pushing 5.1 W into a pair of headphones.
    var attachedHeadline: String {
        if kind == .magSafe { return String(localized: "MagSafe 3 power cable") }
        switch (carriesData, negotiated != nil) {
        case (true, true): return String(localized: "Device + power source")
        case (true, false): return isSourcing ? String(localized: "Data device, drawing power") : String(localized: "Data device")
        case (false, true): return String(localized: "Power source")
        case (false, false):
            return isSourcing
                ? String(localized: "Drawing power — no data link")
                : String(localized: "Cable only — nothing negotiated")
        }
    }

    /// MagSafe carries power only, so USB-C lane and transport rows are noise.
    var describesCable: Bool { kind == .usbC }

    /// How the cable itself is built.
    ///
    /// This used to append a lane-wiring verdict derived from `pins`, which was
    /// wrong: the pin map is stale per-port state that stays behind when the
    /// cable is moved. The same cable read "USB 3.x" in one port and "USB 2.0
    /// + power only" in the other. Only what the hardware states outright is
    /// reported now.
    var cableWiringSummary: String {
        // "Passive" is only a finding once something has interrogated the
        // cable. Where nothing has, the port reports `ActiveCable = No` because
        // that is its default, not because it asked and was told — and printing
        // "Passive" off the back of that states a fact about the cable that
        // nobody established. See `emarkerSilence`.
        var parts: [String] = []
        if isOpticalCable {
            parts.append(String(localized: "Optical"))
        } else if isActiveCable {
            parts.append(String(localized: "Active"))
        } else if emarker != nil || hasPDContract {
            parts.append(String(localized: "Passive"))
        } else {
            parts.append(String(localized: "Not interrogated"))
        }
        if let emarker {
            if emarker.contentsWithheld {
                parts.append(String(localized: "has an e-marker"))
            } else if let speed = emarker.usbSpeed {
                parts.append(speed)
            } else {
                parts.append(String(localized: "e-marker read"))
            }
        }
        return parts.joined(separator: " · ")
    }

    /// This Mac is the device end of the link and something else is the host.
    ///
    /// Worth saying because it is the one that surprises. A Mac is the host
    /// almost always, and the almost is doing real work: plugged into a car's
    /// USB-C port the Mac took the device role and the car ran the bus, which
    /// is a different machine from the one the panel otherwise describes.
    var isDeviceRole: Bool { dataRole == "Device" }

    /// Why the cable said nothing about itself, where that is knowable.
    ///
    /// A cable's e-marker runs off VCONN and answers a Discover Identity
    /// message. Nothing issues one outside a USB-PD negotiation, so on a port
    /// that settled its power by Brick ID or plain Type-C current advertising,
    /// the chip is never asked and an e-marked cable is indistinguishable from
    /// a bare one.
    ///
    /// The car park where this turned up: a BMW's USB-C port ran the whole
    /// connection on Brick ID and Type-C at 5 V and 3 A, with USB 3 data
    /// active, and produced no SOP' node and three SOP nodes with empty
    /// metadata. The cable in it does have an e-marker — it reads fine on a PD
    /// charger — and the panel showed a blank where the chip should be, which
    /// reads as a cheap cable rather than as a question nobody asked.
    ///
    /// Stated one way only. That no negotiation happened is certain and is all
    /// this says. It is emphatically not evidence that the cable *has* a chip:
    /// an unmarked cable is silent here for the ordinary reason.
    var emarkerSilence: String? {
        guard isConnected, emarker == nil, !hasPDContract else { return nil }
        let mechanism = powerSourceKind.map { "on \($0)" } ?? "without a PD contract"
        return "Nothing has asked this cable what it is — the link settled \(mechanism), "
            + "and only a USB-PD negotiation interrogates the chip in the plug. "
            + "An e-marked cable looks the same as a plain one here."
    }

    /// The fastest thing known to have crossed this cable, or what its chip
    /// claims where the Mac publishes that.
    var cableCapability: String {
        if let speed = emarker?.usbSpeed { return speed }
        if let best = TransportName.best(transportsActive.filter { $0 != "CC" }) { return best }
        return String(localized: "Not established")
    }

    /// What the cable is certified to carry.
    ///
    /// Two things can establish this and nothing else can: the cable's own chip
    /// stating a figure, or a contract above 3 A, which is legal only over a
    /// cable whose e-marker declares 5 A. That second one is an inference and
    /// it runs one way — above 3 A proves a 5 A cable, at or below it proves
    /// nothing whatsoever.
    ///
    /// This used to end in `return "Up to 3 A (60 W)"`, reached whenever a
    /// contract existed and was not above 3 A. That is the invalid direction of
    /// the same inference, stated as fact: a 5 A cable carrying a 15 W phone
    /// charger negotiates 3 A like any other, and the panel called it a 60 W
    /// cable — against the 100 W printed on the jacket, which was right. Worse,
    /// it fired on Type-C-only sources, where no PD handshake happens and the
    /// Mac never gets to ask the cable anything at all.
    var currentRating: String {
        if let amps = emarker?.maxAmps {
            if let watts = emarker?.maxWatts {
                return String(format: String(localized: "%.0f A / %.0f W — from the cable's chip"), amps, watts)
            }
            return String(format: String(localized: "%.0f A — from the cable's chip"), amps)
        }
        if isFiveAmpRated { return String(localized: "e-marked for 5 A (100 W+)") }

        // Everything below is the absence of a reading, and says so. Which
        // absence it is happens to be the useful part: it tells you whether
        // there is a capture worth taking here.

        // Sourcing tells us nothing about the e-marker: the Mac caps its own
        // output at 3 A regardless of what the cable could take. Saying "no
        // charger attached" here read as a contradiction whenever a charger was
        // plugged into the *other* port.
        if negotiated == nil {
            return isSourcing
                ? String(localized: "n/a — this Mac is the source")
                : String(localized: "Unknown — nothing negotiated")
        }
        // SOP' rides on the PD protocol. A source advertising a current over
        // the CC line never opens one, so the cable is never interrogated.
        if !hasPDContract {
            return String(localized: "Unknown — Type-C current only, so the cable was never asked")
        }
        // Three different silences, kept apart because they mean different
        // things to whoever is deciding whether a capture here is worth taking.
        // All three are stated as observations rather than as conclusions about
        // the hardware: "nothing answered" is not the same claim as "this cable
        // has no chip in it", and only the first of those was witnessed.
        guard let emarker else {
            return String(localized: "Unknown — no e-marker answered on this cable")
        }
        guard !emarker.contentsWithheld else {
            return String(localized: "Unknown — the e-marker answered with nothing")
        }
        return String(localized: "Unknown — the chip answered without stating a current")
    }


    var activeSummary: String {
        let data = transportsActive.filter { $0 != "CC" }
        if data.isEmpty {
            return isConnected
                ? String(localized: "Power/config only — no data link")
                : String(localized: "Nothing connected")
        }
        return data.map(TransportName.pretty).joined(separator: L10n.listSeparator)
    }

    /// The same fact as `activeSummary`, short enough for a card subtitle.
    var linkSummary: String {
        let data = transportsActive.filter { $0 != "CC" }
        if data.isEmpty {
            return isConnected ? String(localized: "No data link") : String(localized: "Nothing connected")
        }
        return data.map(TransportName.pretty).joined(separator: L10n.listSeparator)
    }
}

enum TransportName {
    static func pretty(_ raw: String) -> String {
        switch raw {
        case "CC": return String(localized: "Configuration channel")
        case "USB2": return "USB 2.0 (480 Mbps)"
        case "USB3": return String(localized: "USB 3.x (up to 10 Gbps)")
        case "CIO": return String(localized: "Thunderbolt / USB4 (40 Gbps)")
        case "DisplayPort": return "DisplayPort"
        default: return raw
        }
    }

    /// The fastest thing a port's supported list implies.
    static func best(_ supported: [String]) -> String? {
        if supported.contains("CIO") { return String(localized: "Thunderbolt / USB 4 (40 Gbps)") }
        if supported.contains("USB3") { return String(localized: "USB 3.x (up to 10 Gbps)") }
        if supported.contains("USB2") { return "USB 2.0 (480 Mbps)" }
        return nil
    }
}

/// Reads Apple's USB-C port controller (AppleHPM) out of the IORegistry.
enum PortMonitor {

    /// The class every USB-C and MagSafe port node conforms to, on every Apple
    /// silicon generation.
    ///
    /// This used to be `AppleHPMInterface`, which is the superclass on M3 and
    /// later (`AppleHPMInterfaceType10/11` here) and nothing at all on M1 and
    /// M2, whose ports are `AppleTCControllerType10/11` and descend from
    /// `IOPort` by another route. An M2 Pro reported every reader answering
    /// except this one: four PHYs, four controllers, four SMC rails, zero
    /// ports (#3). The class names come from whatcable's corpus, which reaches
    /// M1 and M2; matching `IOPort` on this Mac returns exactly the three nodes
    /// `AppleHPMInterface` did. Anything else that conforms is dropped by the
    /// `Port-` and USB-C/MagSafe checks in `read()`.
    static let portClass = "IOPort"

    static func read() -> [PortInfo] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(
            kIOMainPortDefault, IOServiceMatching(portClass), &iterator
        ) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }

        // The SMC names the controller each rail belongs to, so the rails are
        // joined to ports by that name rather than by matching numbers. See
        // `channel(for:)`.
        let channels = SMCMonitor.portChannels()
        // One read for the whole machine rather than one per port.
        let thunderbolt = ThunderboltMonitor.read()
        let phys = PhyMonitor.read()
        var ports: [PortInfo] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            guard let properties = properties(of: service),
                  let description = properties["PortDescription"] as? String,
                  description.hasPrefix("Port-")
            else { continue }

            let number = (properties["PortNumber"] as? NSNumber)?.intValue
            let kind: PortInfo.Kind = description.contains("USB-C") ? .usbC
                : description.contains("MagSafe") ? .magSafe : .other
            // Matching the superclass is what lets M1 and M2 ports in; this is
            // what keeps anything else `IOPort` covers out.
            guard kind != .other else { continue }
            var port = PortInfo(
                name: displayName(description),
                kind: kind,
                number: number,
                isConnected: properties["ConnectionActive"] as? Bool ?? false
            )
            port.controllerUUID = controllerUUID(of: service)
            let channel = self.channel(for: port, among: channels)
            // MagSafe has no VBUS rail to measure, and shares port number 1
            // with USB-C.
            if kind == .usbC, let power = channel?.power {
                port.outputVolts = power.volts
                port.outputAmps = power.amps
                port.outputWatts = power.watts
            }
            if port.isConnected {
                port.sourceDescription = channel?.sourceDescription
            }
            // Socket ID and HPM port number are both logical numbering of the
            // same controllers, and they agree on this Mac. Neither says
            // anything about where the port is on the case — the same caveat
            // that applies to every port number here.
            if kind == .usbC, let number {
                port.thunderbolt = thunderbolt[number]
                // The PHY index is zero-based where HPM port numbers start at
                // one, and there is one of each per port. Same class of
                // assumption as every other port mapping here — and it fails
                // safe: a wrong mapping puts the lane state on a port with
                // nothing plugged into it, where it is suppressed rather than
                // shown against the wrong device.
                port.phy = phys[number - 1]
            }
            port.transportsActive = properties["TransportsActive"] as? [String] ?? []
            port.transportsSupported = properties["TransportsSupported"] as? [String] ?? []
            port.isActiveCable = properties["ActiveCable"] as? Bool ?? false
            port.isOpticalCable = properties["OpticalCable"] as? Bool ?? false
            port.connectionCount = (properties["ConnectionCount"] as? NSNumber)?.intValue

            if let pins = properties["Pin Configuration"] as? [String: Any] {
                port.pins = pins.compactMapValues { ($0 as? NSNumber)?.intValue }
            }

            collectPowerDelivery(under: service, into: &port, depth: 0)
            collectIdentities(under: service, into: &port, depth: 0)
            collectLiquidDetection(under: service, into: &port, depth: 0)
            collectTransportState(under: service, into: &port, depth: 0)
            port.tunnels.sort { ($0.name, $0.index) < ($1.name, $1.index) }
            ports.append(port)
        }

        let displays = DisplayMonitor.read()

        // The controller's own account: it names the port each display arrived
        // on, its trained lane count, and its per-lane rate.
        let links = DisplayLinkMonitor.joinModes(DisplayLinkMonitor.read(), displays: displays)
        for index in ports.indices where ports[index].kind == .usbC && ports[index].isConnected {
            guard let number = ports[index].number else { continue }
            ports[index].displayLinks = links.filter { $0.portNumber == number && $0.isActive }
        }

        // Attribute the sole external display to the sole connected port
        // carrying DisplayPort, as a fallback for monitors that publish no EDID
        // serial for `joinModes` to key on. Gated on `isConnected` because
        // `AppleTypeCPhy` keeps reporting its last lane assignment when idle.
        let carrying = ports.indices.filter {
            ports[$0].isConnected && (
                !ports[$0].displayLinks.isEmpty
                || ports[$0].phy?.activeLanes.contains { $0.transport == "DisplayPort" } == true
            )
        }
        if carrying.count == 1, let display = DisplayMonitor.soleExternal(from: displays) {
            ports[carrying[0]].display = display
        }

        // Connected ports first, then by name, so the interesting one is on top.
        return ports.sorted {
            $0.isConnected == $1.isConnected ? $0.name < $1.name : $0.isConnected
        }
    }

    /// The PD contract hangs a couple of levels below the port, under "Power In".
    private static func collectPowerDelivery(under service: io_registry_entry_t, into port: inout PortInfo, depth: Int) {
        guard depth < 3 else { return }
        var iterator: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(service, kIOServicePlane, &iterator) == KERN_SUCCESS else { return }
        defer { IOObjectRelease(iterator) }

        while case let child = IOIteratorNext(iterator), child != 0 {
            defer { IOObjectRelease(child) }
            // A port offers power by several mechanisms at once — USB-PD, plain
            // Type-C current advertising, Brick ID — and exactly one of them
            // wins. Reading only the USB-PD child meant a source that never did
            // a PD handshake looked like no source at all, so a monitor feeding
            // this Mac 5 V at 3 A read as "data only" while the header counted
            // it as charging.
            if let properties = properties(of: child),
               let kind = properties["PowerSourceName"] as? String,
               let winner = (properties["WinningPowerSourceOption"] as? [String: Any]).flatMap(option),
               port.negotiated == nil || kind == "USB-PD" {
                port.negotiated = winner
                port.powerSourceKind = kind
                port.powerOptions = (properties["PowerSourceOptions"] as? [[String: Any]] ?? [])
                    .compactMap(option)
                    .sorted { $0.volts < $1.volts }
            }
            collectPowerDelivery(under: child, into: &port, depth: depth + 1)
        }
    }

    /// Per-transport state, which hangs one level below the port as a child per
    /// wire protocol — CC, USB2, DisplayPort.
    ///
    /// Each transport answers separately, and the answers are not equally
    /// interesting: the CC line is never restricted and never needs authorising,
    /// while the data transports are exactly where macOS's accessory policy
    /// shows up. So take the most specific answer any transport gives rather
    /// than whichever happens to be enumerated last.
    private static func collectTransportState(
        under service: io_registry_entry_t, into port: inout PortInfo, depth: Int,
        insideCIO: Bool = false
    ) {
        guard depth < 3 else { return }
        var iterator: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(service, kIOServicePlane, &iterator) == KERN_SUCCESS else { return }
        defer { IOObjectRelease(iterator) }

        while case let child = IOIteratorNext(iterator), child != 0 {
            defer { IOObjectRelease(child) }
            if IOObjectConformsTo(child, "IOPortTransportState") != 0, let properties = properties(of: child) {
                // The CC node is the one transport that answers about the
                // socket rather than about a protocol running over it.
                if IOObjectConformsTo(child, "IOPortTransportStateCC") != 0 {
                    let cc = connectionState(from: properties)
                    port.ccActive = cc.active
                    port.authentication = cc.authentication
                }
                if properties["Tunneled"] as? Bool == true { port.isTunnelled = true }
                // Position in the tree, not the `Tunneled` flag, is what makes
                // something a tunnel: these nodes hang below the port's CIO
                // node precisely because they are riding inside it. The flag
                // agrees where it is published and is not always.
                if insideCIO, let name = (properties["TransportTypeDescription"] as? String)?.nilIfEmpty {
                    port.tunnels.append(PortTunnel(
                        name: name,
                        index: (properties["Index"] as? NSNumber)?.intValue ?? 0,
                        isActive: properties["Active"] as? Bool ?? false
                    ))
                }
                if properties["TRM_TransportRestricted"] as? Bool == true { port.isRestricted = true }
                if let role = properties["DataRoleDescription"] as? String, !role.isEmpty {
                    port.dataRole = role
                }
                if let state = properties["TRM_StateDescription"] as? String, !state.isEmpty {
                    port.restrictionState = state
                }
                if let profile = properties["TRM_ProfileDescription"] as? String, !profile.isEmpty {
                    port.restrictionProfile = profile
                }
                // "Not Required" is the default every idle transport reports;
                // anything else is the policy actually having had an opinion.
                if let status = properties["AuthorizationStatusDescription"] as? String,
                   !status.isEmpty, status != "Not Required" || port.authorization == nil {
                    port.authorization = status
                }
            }
            let isCIO = insideCIO
                || (properties(of: child)?["TransportTypeDescription"] as? String) == "CIO"
            collectTransportState(under: child, into: &port, depth: depth + 1, insideCIO: isCIO)
        }
    }

    /// What the CC line says about the socket, from one `IOPortTransportStateCC`
    /// node. Split from the walk so a recorded node replays through it.
    ///
    /// `AuthenticationStatusDescription` reads "Idle" on a port nothing has
    /// ever tried to authenticate on, which is not a state worth a line, so it
    /// is dropped here rather than in the view. Same treatment `authorization`
    /// already gives "Not Required".
    static func connectionState(
        from properties: [String: Any]
    ) -> (active: Bool, authentication: String?) {
        let active = properties["Active"] as? Bool ?? false
        var authentication = (properties["AuthenticationStatusDescription"] as? String)?.nilIfEmpty
        if authentication == "Idle" { authentication = nil }
        return (active, authentication)
    }

    /// Hunts for the PD Discover Identity nodes, which hang under the port's
    /// CC child: SOP' is the chip in the cable, SOP is whatever is on the far
    /// end of it.
    ///
    /// Both are collected because a cable plugged in on its own has no far end
    /// to answer at SOP, so its e-marker answers at the SOP address instead and
    /// declares its cable identity there. Taking only SOP' missed those
    /// entirely, and taking only SOP would have mistaken a charger for a cable.
    private static func collectIdentities(under service: io_registry_entry_t, into port: inout PortInfo, depth: Int) {
        guard depth < 4 else { return }
        var iterator: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(service, kIOServicePlane, &iterator) == KERN_SUCCESS else { return }
        defer { IOObjectRelease(iterator) }

        while case let child = IOIteratorNext(iterator), child != 0 {
            defer { IOObjectRelease(child) }

            // SOP' is tested first because it is a subclass of SOP: a SOP'
            // node conforms to both, and testing the base class first would
            // file every cable chip as the thing on the far end.
            if IOObjectConformsTo(child, "IOPortTransportComponentCCUSBPDSOPp") != 0,
               let properties = properties(of: child) {
                port.emarker = preferred(port.emarker, identity(from: properties))
            } else if IOObjectConformsTo(child, "IOPortTransportComponentCCUSBPDSOP") != 0,
                      let properties = properties(of: child) {
                let responder = identity(from: properties)
                // A responder that calls itself a passive or active cable is
                // the cable, whichever address it answered at.
                if responder.productType == 3 || responder.productType == 4 {
                    port.emarker = preferred(port.emarker, responder)
                } else if responder.identifiesItself {
                    port.partner = preferred(port.partner, responder)
                }
            }
            collectIdentities(under: child, into: &port, depth: depth + 1)
        }
    }

    /// Finds the port's liquid-detection node, which sits alongside its
    /// transports rather than under them.
    private static func collectLiquidDetection(under service: io_registry_entry_t, into port: inout PortInfo, depth: Int) {
        guard depth < 3, port.liquid == nil else { return }
        var iterator: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(service, kIOServicePlane, &iterator) == KERN_SUCCESS else { return }
        defer { IOObjectRelease(iterator) }

        while case let child = IOIteratorNext(iterator), child != 0 {
            defer { IOObjectRelease(child) }
            if let properties = properties(of: child),
               properties["FeatureTypeDescription"] as? String == "LDCM" {
                port.liquid = liquidDetection(from: properties)
                return
            }
            collectLiquidDetection(under: child, into: &port, depth: depth + 1)
            if port.liquid != nil { return }
        }
    }

    /// Decodes one `LDCM` node. Split from the walk so captures replay through it.
    static func liquidDetection(from properties: [String: Any]) -> LiquidDetection {
        var liquid = LiquidDetection()
        liquid.detected = properties["LiquidDetected"] as? Bool ?? false
        liquid.state = (properties["StateDescription"] as? String)?.nilIfEmpty
        liquid.mitigationsEnabled = properties["MitigationsEnabled"] as? Bool ?? false
        // A status of zero is the circuit sitting quiet; anything else is it
        // having taken action.
        liquid.mitigationsActive = (properties["MitigationsStatus"] as? NSNumber)?.intValue ?? 0 != 0
        liquid.userOverride = properties["UserOverrideActive"] as? Bool ?? false
        return liquid
    }

    /// Keeps whichever of two readings of the same endpoint actually says
    /// something.
    ///
    /// A port can publish more than one node for the same address, and the
    /// walk has no way to know which order it will meet them in. Assigning
    /// unconditionally meant an empty node met second could wipe out a chip
    /// that had already answered in full.
    private static func preferred(_ existing: CableEMarker?, _ candidate: CableEMarker) -> CableEMarker {
        guard let existing else { return candidate }
        if existing.contentsWithheld, !candidate.contentsWithheld { return candidate }
        return existing
    }

    /// Decodes one Discover Identity node's property dictionary.
    ///
    /// Split from the registry walk above so recorded captures can be replayed
    /// through it — `--selftest` does exactly that, and this is the function
    /// that was silently wrong for as long as it was only reachable through
    /// live hardware.
    ///
    /// The identity fields are published twice: flat on the node, and again
    /// inside `Metadata`. Only `Metadata` ever carries the VDOs, so it is read
    /// first and the flat copies are the fallback.
    static func identity(from properties: [String: Any]) -> CableEMarker {
        let metadata = properties["Metadata"] as? [String: Any] ?? [:]
        var identity = CableEMarker()
        identity.specificationRevision = int(metadata["Specification Revision"])
            ?? int(properties["Specification Revision"])
        identity.vendorID = int(metadata["Vendor ID"]) ?? int(properties["Vendor ID"])
        identity.productID = int(metadata["Product ID"]) ?? int(properties["Product ID"])
        identity.productType = int(metadata["Product Type"]) ?? int(properties["Product Type"])
        identity.productTypeDescription = (metadata["Product Type Description"] as? String)
            ?? (properties["Product Type Description"] as? String)
        identity.vdos = vdos(from: metadata["VDOs"] ?? properties["VDOs"])
        return identity
    }

    /// VDOs arrive as an array of four-byte blobs, least significant byte first.
    ///
    /// The byte order is checkable without a spec to hand: the ID Header VDO
    /// carries the vendor ID in its low 16 bits, and the same node publishes
    /// that vendor ID as a plain integer alongside. Read little-endian the two
    /// agree; read the other way round they never do.
    private static func vdos(from raw: Any?) -> [UInt32] {
        guard let entries = raw as? [Any] else { return [] }
        return entries.compactMap { entry in
            if let number = entry as? NSNumber { return number.uint32Value }
            guard let data = entry as? Data, data.count >= 4 else { return nil }
            return data.prefix(4).reversed().reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        }
    }

    private static func int(_ value: Any?) -> Int? {
        if let number = value as? NSNumber { return number.intValue }
        if let data = value as? Data {
            return data.reduce(0) { ($0 << 8) | Int($1) }
        }
        return nil
    }

    private static func option(_ raw: [String: Any]) -> PowerOption? {
        guard let mA = (raw["Max Current (mA)"] as? NSNumber)?.doubleValue,
              let mW = (raw["Max Power (mW)"] as? NSNumber)?.doubleValue,
              mA > 0, mW > 0
        else { return nil }
        return PowerOption(milliamps: mA, milliwatts: mW)
    }

    /// "Port-USB-C@1" -> "USB-C (front)", "Port-MagSafe 3@1" -> "MagSafe 3"
    ///
    /// Port numbering says nothing about physical position, so the mapping was
    /// established by hand on this Mac: port 2 sits beside MagSafe, port 1 is
    /// the one toward the front edge. Both are on the left side.
    ///
    /// Parenthesised rather than "USB-C · nearer you" because these names are
    /// joined into " · "-separated subtitles, where a name containing its own
    /// separator reads as two fields.
    private static func displayName(_ description: String) -> String {
        let body = description.replacingOccurrences(of: "Port-", with: "")
        let parts = body.split(separator: "@")
        let kind = String(parts.first ?? "Port")
        guard kind == "USB-C", let index = parts.last else { return kind }

        switch index {
        case "1": return "USB-C (front)"
        case "2": return "USB-C (rear)"
        default: return "USB-C \(index)"
        }
    }

    /// Which SMC rail belongs to this port.
    ///
    /// Preferred route is the controller UUID: the port's controller node
    /// publishes `UUID`, the SMC publishes the same value as `D<n>UI`, and
    /// matching them is an identity rather than an inference. On this Mac D1UI
    /// is B918D52A-F329-3551-66A6-2B5FDC393D64, which is the `UUID` of the
    /// `AppleHPMDeviceHALType3` node that Port-USB-C@1 hangs off; D2UI is the
    /// one behind Port-USB-C@2.
    ///
    /// The old rule — rail number equals port number — is kept only for a
    /// machine whose SMC publishes no `D<n>UI` at all, where it is the best
    /// that can be done and is what Wattson has always done. It is not used as
    /// a fallback for an individual port that fails to match: on a machine that
    /// does publish the key, a port that matches nothing has genuinely told us
    /// nothing, and guessing there is how a port's measured VBUS ends up
    /// credited to its neighbour.
    static func channel(
        for port: PortInfo, among channels: [SMCMonitor.PortChannel]
    ) -> SMCMonitor.PortChannel? {
        if channels.contains(where: { $0.controllerUUID != nil }) {
            guard let uuid = port.controllerUUID else { return nil }
            return channels.first { $0.controllerUUID == uuid }
        }
        guard let number = port.number else { return nil }
        return channels.first { $0.index == number }
    }

    /// The port controller's UUID, normalised to the form the SMC uses.
    ///
    /// The controller is the port node's parent: `Port-USB-C@1` hangs off an
    /// `AppleHPMDeviceHALType3` node, and the UUID is on the parent, not the
    /// port. Matched on the property rather than the parent's class, which is
    /// versioned the same way the liquid-detection node's is.
    private static func controllerUUID(of service: io_registry_entry_t) -> String? {
        var parent: io_registry_entry_t = 0
        guard IORegistryEntryGetParentEntry(service, kIOServicePlane, &parent) == KERN_SUCCESS
        else { return nil }
        defer { IOObjectRelease(parent) }
        guard let uuid = properties(of: parent)?["UUID"] as? String else { return nil }
        return normalisedUUID(uuid)
    }

    /// "B918D52A-F329-..." -> "b918d52af329...". The SMC carries the same
    /// sixteen bytes with no dashes and no case, so both sides are reduced to
    /// that before they are compared.
    static func normalisedUUID(_ value: String) -> String? {
        let hex = value.lowercased().filter { $0.isHexDigit }
        guard hex.count == 32 else { return nil }
        return hex
    }

    private static func properties(of service: io_registry_entry_t) -> [String: Any]? {
        var unmanaged: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(service, &unmanaged, kCFAllocatorDefault, 0) == KERN_SUCCESS
        else { return nil }
        return unmanaged?.takeRetainedValue() as? [String: Any]
    }
}

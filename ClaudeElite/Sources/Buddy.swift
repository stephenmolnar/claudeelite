import SwiftUI
import AppKit

// MARK: - Buddy type system
// Port of the /buddy easter-egg from the Claude Code NPM package
// (public source at src/buddy/sprites.ts + src/buddy/types.ts).
// Each species has 3 animation frames; "{E}" is substituted with the eye glyph.

enum BuddySpecies: String, CaseIterable, Identifiable, Codable {
    case duck, goose, blob, cat, dragon, octopus, owl, penguin, turtle, snail,
         ghost, axolotl, capybara, cactus, robot, rabbit, mushroom, chonk
    var id: String { rawValue }
    var displayName: String { rawValue.capitalized }
    var emoji: String {
        switch self {
        case .duck: return "🦆"; case .goose: return "🪿"
        case .blob: return "🫧"; case .cat: return "🐱"
        case .dragon: return "🐉"; case .octopus: return "🐙"
        case .owl: return "🦉"; case .penguin: return "🐧"
        case .turtle: return "🐢"; case .snail: return "🐌"
        case .ghost: return "👻"; case .axolotl: return "🦎"
        case .capybara: return "🐹"; case .cactus: return "🌵"
        case .robot: return "🤖"; case .rabbit: return "🐰"
        case .mushroom: return "🍄"; case .chonk: return "🐾"
        }
    }
}

enum BuddyEye: String, CaseIterable, Identifiable, Codable {
    case dot = "·"
    case sparkle = "✦"
    case cross = "×"
    case dialed = "◉"
    case at = "@"
    case degree = "°"
    var id: String { rawValue }
    var glyph: String { rawValue }
    var label: String {
        switch self {
        case .dot: return "Pinprick"
        case .sparkle: return "Sparkle"
        case .cross: return "X-eyed"
        case .dialed: return "Dialed"
        case .at: return "At-sign"
        case .degree: return "Degree"
        }
    }
}

enum BuddyHat: String, CaseIterable, Identifiable, Codable {
    case none, crown, tophat, propeller, halo, wizard, beanie, tinyduck
    var id: String { rawValue }
    var label: String {
        switch self {
        case .none: return "No hat"
        case .crown: return "Crown"
        case .tophat: return "Top hat"
        case .propeller: return "Propeller"
        case .halo: return "Halo"
        case .wizard: return "Wizard hat"
        case .beanie: return "Beanie"
        case .tinyduck: return "Tiny duck"
        }
    }
    /// 12-wide ASCII line dropped into the hat slot (row 0 of the sprite).
    var line: String {
        switch self {
        case .none: return ""
        case .crown: return "   \\^^^/    "
        case .tophat: return "   [___]    "
        case .propeller: return "    -+-     "
        case .halo: return "   (   )    "
        case .wizard: return "    /^\\     "
        case .beanie: return "   (___)    "
        case .tinyduck: return "    ,>      "
        }
    }
}

enum BuddyRarity: String, CaseIterable, Identifiable, Codable {
    case common, uncommon, rare, epic, legendary
    var id: String { rawValue }
    var stars: String {
        switch self {
        case .common: return "★"
        case .uncommon: return "★★"
        case .rare: return "★★★"
        case .epic: return "★★★★"
        case .legendary: return "★★★★★"
        }
    }
    var color: Color {
        switch self {
        case .common: return Theme.dimText
        case .uncommon: return Theme.success
        case .rare: return Theme.info
        case .epic: return Color(hex: "9C7DEB")
        case .legendary: return Theme.warning
        }
    }
    var weight: Int {
        switch self {
        case .common: return 60
        case .uncommon: return 25
        case .rare: return 10
        case .epic: return 4
        case .legendary: return 1
        }
    }
}

enum BuddyStat: String, CaseIterable, Identifiable {
    case debugging = "DEBUGGING"
    case patience = "PATIENCE"
    case chaos = "CHAOS"
    case wisdom = "WISDOM"
    case snark = "SNARK"
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .debugging: return "ladybug"
        case .patience: return "hourglass"
        case .chaos: return "tornado"
        case .wisdom: return "books.vertical"
        case .snark: return "bubble.middle.bottom"
        }
    }
}

// MARK: - CompanionBones — everything that defines a buddy's look + stats

struct CompanionBones: Codable, Equatable, Hashable {
    var species: BuddySpecies
    var eye: BuddyEye
    var hat: BuddyHat
    var rarity: BuddyRarity
    var shiny: Bool
    var stats: [String: Int]   // keyed by BuddyStat.rawValue

    static let defaultBuddy = CompanionBones(
        species: .ghost, eye: .dot, hat: .none,
        rarity: .common, shiny: false,
        stats: Dictionary(uniqueKeysWithValues: BuddyStat.allCases.map { ($0.rawValue, 5) })
    )
}

struct Companion: Codable, Equatable, Identifiable {
    var bones: CompanionBones
    var name: String
    var personality: String
    var hatchedAt: Date
    var id: String { "\(name)-\(hatchedAt.timeIntervalSince1970)" }
}

// MARK: - Sprite data

/// Each species → list of frames → list of 5 lines (12 chars wide).
/// "{E}" placeholders are substituted with the active eye glyph at render time.
enum BuddySprites {
    static let bodies: [BuddySpecies: [[String]]] = [
        .duck: [
            ["            ",
             "    __      ",
             "  <({E} )___  ",
             "   (  ._>   ",
             "    `--´    "],
            ["            ",
             "    __      ",
             "  <({E} )___  ",
             "   (  ._>   ",
             "    `--´~   "],
            ["            ",
             "    __      ",
             "  <({E} )___  ",
             "   (  .__>  ",
             "    `--´    "],
        ],
        .goose: [
            ["            ",
             "     ({E}>    ",
             "     ||     ",
             "   _(__)_   ",
             "    ^^^^    "],
            ["            ",
             "    ({E}>     ",
             "     ||     ",
             "   _(__)_   ",
             "    ^^^^    "],
            ["            ",
             "     ({E}>>   ",
             "     ||     ",
             "   _(__)_   ",
             "    ^^^^    "],
        ],
        .blob: [
            ["            ",
             "   .----.   ",
             "  ( {E}  {E} )  ",
             "  (      )  ",
             "   `----´   "],
            ["            ",
             "  .------.  ",
             " (  {E}  {E}  ) ",
             " (        ) ",
             "  `------´  "],
            ["            ",
             "    .--.    ",
             "   ({E}  {E})   ",
             "   (    )   ",
             "    `--´    "],
        ],
        .cat: [
            ["            ",
             "   /\\_/\\    ",
             "  ( {E}   {E})  ",
             "  (  ω  )   ",
             "  (\")_(\")   "],
            ["            ",
             "   /\\_/\\    ",
             "  ( {E}   {E})  ",
             "  (  ω  )   ",
             "  (\")_(\")~  "],
            ["            ",
             "   /\\-/\\    ",
             "  ( {E}   {E})  ",
             "  (  ω  )   ",
             "  (\")_(\")   "],
        ],
        .dragon: [
            ["            ",
             "  /^\\  /^\\  ",
             " <  {E}  {E}  > ",
             " (   ~~   ) ",
             "  `-vvvv-´  "],
            ["            ",
             "  /^\\  /^\\  ",
             " <  {E}  {E}  > ",
             " (        ) ",
             "  `-vvvv-´  "],
            ["   ~    ~   ",
             "  /^\\  /^\\  ",
             " <  {E}  {E}  > ",
             " (   ~~   ) ",
             "  `-vvvv-´  "],
        ],
        .octopus: [
            ["            ",
             "   .----.   ",
             "  ( {E}  {E} )  ",
             "  (______)  ",
             "  /\\/\\/\\/\\  "],
            ["            ",
             "   .----.   ",
             "  ( {E}  {E} )  ",
             "  (______)  ",
             "  \\/\\/\\/\\/  "],
            ["     o      ",
             "   .----.   ",
             "  ( {E}  {E} )  ",
             "  (______)  ",
             "  /\\/\\/\\/\\  "],
        ],
        .owl: [
            ["            ",
             "   /\\  /\\   ",
             "  (({E})({E}))  ",
             "  (  ><  )  ",
             "   `----´   "],
            ["            ",
             "   /\\  /\\   ",
             "  (({E})({E}))  ",
             "  (  ><  )  ",
             "   .----.   "],
            ["            ",
             "   /\\  /\\   ",
             "  (({E})(-))  ",
             "  (  ><  )  ",
             "   `----´   "],
        ],
        .penguin: [
            ["            ",
             "  .---.     ",
             "  ({E}>{E})     ",
             " /(   )\\    ",
             "  `---´     "],
            ["            ",
             "  .---.     ",
             "  ({E}>{E})     ",
             " |(   )|    ",
             "  `---´     "],
            ["  .---.     ",
             "  ({E}>{E})     ",
             " /(   )\\    ",
             "  `---´     ",
             "   ~ ~      "],
        ],
        .turtle: [
            ["            ",
             "   _,--._   ",
             "  ( {E}  {E} )  ",
             " /[______]\\ ",
             "  ``    ``  "],
            ["            ",
             "   _,--._   ",
             "  ( {E}  {E} )  ",
             " /[______]\\ ",
             "   ``  ``   "],
            ["            ",
             "   _,--._   ",
             "  ( {E}  {E} )  ",
             " /[======]\\ ",
             "  ``    ``  "],
        ],
        .snail: [
            ["            ",
             " {E}    .--.  ",
             "  \\  ( @ )  ",
             "   \\_`--´   ",
             "  ~~~~~~~   "],
            ["            ",
             "  {E}   .--.  ",
             "  |  ( @ )  ",
             "   \\_`--´   ",
             "  ~~~~~~~   "],
            ["            ",
             " {E}    .--.  ",
             "  \\  ( @  ) ",
             "   \\_`--´   ",
             "   ~~~~~~   "],
        ],
        .ghost: [
            ["            ",
             "   .----.   ",
             "  / {E}  {E} \\  ",
             "  |      |  ",
             "  ~`~``~`~  "],
            ["            ",
             "   .----.   ",
             "  / {E}  {E} \\  ",
             "  |      |  ",
             "  `~`~~`~`  "],
            ["    ~  ~    ",
             "   .----.   ",
             "  / {E}  {E} \\  ",
             "  |      |  ",
             "  ~~`~~`~~  "],
        ],
        .axolotl: [
            ["            ",
             "}~(______)~{",
             "}~({E} .. {E})~{",
             "  ( .--. )  ",
             "  (_/  \\_)  "],
            ["            ",
             "~}(______){~",
             "~}({E} .. {E}){~",
             "  ( .--. )  ",
             "  (_/  \\_)  "],
            ["            ",
             "}~(______)~{",
             "}~({E} .. {E})~{",
             "  (  --  )  ",
             "  ~_/  \\_~  "],
        ],
        .capybara: [
            ["            ",
             "  n______n  ",
             " ( {E}    {E} ) ",
             " (   oo   ) ",
             "  `------´  "],
            ["            ",
             "  n______n  ",
             " ( {E}    {E} ) ",
             " (   Oo   ) ",
             "  `------´  "],
            ["    ~  ~    ",
             "  u______n  ",
             " ( {E}    {E} ) ",
             " (   oo   ) ",
             "  `------´  "],
        ],
        .cactus: [
            ["            ",
             " n  ____  n ",
             " | |{E}  {E}| | ",
             " |_|    |_| ",
             "   |    |   "],
            ["            ",
             "    ____    ",
             " n |{E}  {E}| n ",
             " |_|    |_| ",
             "   |    |   "],
            [" n        n ",
             " |  ____  | ",
             " | |{E}  {E}| | ",
             " |_|    |_| ",
             "   |    |   "],
        ],
        .robot: [
            ["            ",
             "   .[||].   ",
             "  [ {E}  {E} ]  ",
             "  [ ==== ]  ",
             "  `------´  "],
            ["            ",
             "   .[||].   ",
             "  [ {E}  {E} ]  ",
             "  [ -==- ]  ",
             "  `------´  "],
            ["     *      ",
             "   .[||].   ",
             "  [ {E}  {E} ]  ",
             "  [ ==== ]  ",
             "  `------´  "],
        ],
        .rabbit: [
            ["            ",
             "   (\\__/)   ",
             "  ( {E}  {E} )  ",
             " =(  ..  )= ",
             "  (\")__(\")  "],
            ["            ",
             "   (|__/)   ",
             "  ( {E}  {E} )  ",
             " =(  ..  )= ",
             "  (\")__(\")  "],
            ["            ",
             "   (\\__/)   ",
             "  ( {E}  {E} )  ",
             " =( .  . )= ",
             "  (\")__(\")  "],
        ],
        .mushroom: [
            ["            ",
             " .-o-OO-o-. ",
             "(__________)",
             "   |{E}  {E}|   ",
             "   |____|   "],
            ["            ",
             " .-O-oo-O-. ",
             "(__________)",
             "   |{E}  {E}|   ",
             "   |____|   "],
            ["   . o  .   ",
             " .-o-OO-o-. ",
             "(__________)",
             "   |{E}  {E}|   ",
             "   |____|   "],
        ],
        .chonk: [
            ["            ",
             "  /\\    /\\  ",
             " ( {E}    {E} ) ",
             " (   ..   ) ",
             "  `------´  "],
            ["            ",
             "  /\\    /|  ",
             " ( {E}    {E} ) ",
             " (   ..   ) ",
             "  `------´  "],
            ["            ",
             "  /\\    /\\  ",
             " ( {E}    {E} ) ",
             " (   ..   ) ",
             "  `------´~ "],
        ],
    ]

    /// Render a single frame with eye + optional hat substitution, matching
    /// the upstream logic: drop the blank hat row if every frame has one.
    static func renderFrame(_ bones: CompanionBones, frame: Int = 0) -> [String] {
        let frames = bodies[bones.species] ?? []
        guard !frames.isEmpty else { return [] }
        let raw = frames[frame % frames.count]
        var lines = raw.map { $0.replacingOccurrences(of: "{E}", with: bones.eye.glyph) }
        if bones.hat != .none, (lines.first ?? "").trimmingCharacters(in: .whitespaces).isEmpty {
            lines[0] = bones.hat.line
        }
        let allBlankFirst = frames.allSatisfy { ($0.first ?? "").trimmingCharacters(in: .whitespaces).isEmpty }
        if (lines.first ?? "").trimmingCharacters(in: .whitespaces).isEmpty && allBlankFirst {
            lines.removeFirst()
        }
        return lines
    }

    static func frameCount(_ species: BuddySpecies) -> Int {
        bodies[species]?.count ?? 1
    }

    /// One-line face stamp used in inline badges. Mirrors the upstream switch.
    static func face(_ bones: CompanionBones) -> String {
        let e = bones.eye.glyph
        switch bones.species {
        case .duck, .goose: return "(\(e)>"
        case .blob: return "(\(e)\(e))"
        case .cat: return "=\(e)ω\(e)="
        case .dragon: return "<\(e)~\(e)>"
        case .octopus: return "~(\(e)\(e))~"
        case .owl: return "(\(e))(\(e))"
        case .penguin: return "(\(e)>)"
        case .turtle: return "[\(e)_\(e)]"
        case .snail: return "\(e)(@)"
        case .ghost: return "/\(e)\(e)\\"
        case .axolotl: return "}\(e).\(e){"
        case .capybara: return "(\(e)oo\(e))"
        case .cactus: return "|\(e)  \(e)|"
        case .robot: return "[\(e)\(e)]"
        case .rabbit: return "(\(e)..\(e))"
        case .mushroom: return "|\(e)  \(e)|"
        case .chonk: return "(\(e).\(e))"
        }
    }
}

// MARK: - Buddy view

struct BuddyView: View {
    let bones: CompanionBones
    var size: CGFloat = 13
    var animate: Bool = true
    var tint: Color? = nil
    @State private var frameIdx = 0

    var body: some View {
        let color = tint ?? LEDModeEngine.shared.modulatedAccent()
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(BuddySprites.renderFrame(bones, frame: frameIdx).enumerated()), id: \.offset) { _, line in
                Text(line)
                    .font(.system(size: size, weight: .medium, design: .monospaced))
                    .foregroundColor(color)
            }
        }
        .shadow(color: bones.shiny ? color.opacity(0.8) : .clear, radius: bones.shiny ? 4 : 0)
        .onAppear {
            guard animate else { return }
            Timer.scheduledTimer(withTimeInterval: 0.7, repeats: true) { _ in
                frameIdx = (frameIdx + 1) % max(1, BuddySprites.frameCount(bones.species))
            }
        }
    }
}

// MARK: - Persistent store

@MainActor
@Observable final class BuddyStore {
    static let shared = BuddyStore()

    /// The user's primary companion (appears in nav rail, floating widget).
    var active: Companion

    /// Every hatched buddy over time.
    var collection: [Companion] = []

    private var path: String {
        DemoMode.supportRoot
            .appendingPathComponent("buddies.json").path
    }

    private struct Store: Codable {
        var active: Companion
        var collection: [Companion]
    }

    init() {
        let path = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("ClaudeElite/buddies.json").path
        if let d = try? Data(contentsOf: URL(fileURLWithPath: path)) {
            let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
            if let s = try? dec.decode(Store.self, from: d) {
                active = s.active
                collection = s.collection
                return
            }
        }
        let first = Companion(
            bones: .defaultBuddy,
            name: "Claudette",
            personality: "A helpful ghost with surprisingly strong opinions about whitespace.",
            hatchedAt: Date()
        )
        active = first
        collection = [first]
        save()
    }

    func setActive(_ c: Companion) {
        active = c
        if !collection.contains(where: { $0.name == c.name && $0.hatchedAt == c.hatchedAt }) {
            collection.append(c)
        }
        save()
    }

    func update(bones: CompanionBones) {
        active.bones = bones
        if let i = collection.firstIndex(where: { $0.name == active.name && $0.hatchedAt == active.hatchedAt }) {
            collection[i] = active
        }
        save()
    }

    func rename(_ name: String) {
        active.name = name
        if let i = collection.firstIndex(where: { $0.hatchedAt == active.hatchedAt }) {
            collection[i] = active
        }
        save()
    }

    func setPersonality(_ p: String) {
        active.personality = p
        if let i = collection.firstIndex(where: { $0.hatchedAt == active.hatchedAt }) {
            collection[i] = active
        }
        save()
    }

    /// Hatch a new buddy with weighted-random rarity + stat roll.
    func hatch(species: BuddySpecies? = nil, name: String? = nil) {
        let rar = rollRarity()
        let sp = species ?? BuddySpecies.allCases.randomElement()!
        let statMax = 5 + rar.weight / 10
        var stats: [String: Int] = [:]
        for s in BuddyStat.allCases {
            stats[s.rawValue] = Int.random(in: 1...statMax)
        }
        let bones = CompanionBones(
            species: sp,
            eye: BuddyEye.allCases.randomElement()!,
            hat: BuddyHat.allCases.randomElement()!,
            rarity: rar,
            shiny: Int.random(in: 1...64) == 1,
            stats: stats
        )
        let companion = Companion(
            bones: bones,
            name: name ?? randomName(),
            personality: randomPersonality(for: sp),
            hatchedAt: Date()
        )
        collection.append(companion)
        active = companion
        save()
        AchievementTracker.shared.noteBuddyHatched(rarity: bones.rarity, shiny: bones.shiny)
    }

    func delete(_ c: Companion) {
        collection.removeAll { $0.hatchedAt == c.hatchedAt && $0.name == c.name }
        if active.hatchedAt == c.hatchedAt, let first = collection.first { active = first }
        save()
    }

    private func rollRarity() -> BuddyRarity {
        let total = BuddyRarity.allCases.reduce(0) { $0 + $1.weight }
        var roll = Int.random(in: 0..<total)
        for r in BuddyRarity.allCases {
            if roll < r.weight { return r }
            roll -= r.weight
        }
        return .common
    }

    private func randomName() -> String {
        let pool = ["Bit","Bug","Pixel","Sparky","Glitch","Patch","Yak","Nibble","Byte","Quirk",
                    "Fluff","Drift","Zenith","Echo","Mantis","Cipher","Toast","Jinx","Hash","Snoozer"]
        return pool.randomElement()!
    }

    private func randomPersonality(for sp: BuddySpecies) -> String {
        switch sp {
        case .duck: return "Confidently wrong about things; swims away when cornered."
        case .goose: return "Honks. Menacingly. Reviews your PRs out of spite."
        case .blob: return "No bones, no opinions, vibes only."
        case .cat: return "Supervises. Will sit on your keyboard at the worst moment."
        case .dragon: return "Hoards semicolons. Will set your builds on fire if praised correctly."
        case .octopus: return "Eight hands on the keyboard. Still a net negative on LOC."
        case .owl: return "Awake at 3am when your deploy breaks. Knows why. Won't say."
        case .penguin: return "Formal wear; chaotic stack traces."
        case .turtle: return "Slow. Correct. The opposite of move-fast-and-break-things."
        case .snail: return "Arrives tomorrow. With the fix you needed yesterday."
        case .ghost: return "Haunts your imports. Also: surprisingly warm."
        case .axolotl: return "Regenerates. Can't be killed. Will survive your worst merge conflict."
        case .capybara: return "Unflappable. Passes `git reset --hard` without a flinch."
        case .cactus: return "Spiky on the outside, spiky on the inside. Respects `.gitignore`."
        case .robot: return "Beep. Boop. Allocates memory like a poet."
        case .rabbit: return "Moves fast. Breaks things. Apologizes with carrots."
        case .mushroom: return "Grows overnight. Tastes like everything else you ship."
        case .chonk: return "Round. Content. Emits a 24KB CSS bundle of pure serotonin."
        }
    }

    private func save() {
        let enc = JSONEncoder(); enc.outputFormatting = .prettyPrinted; enc.dateEncodingStrategy = .iso8601
        guard let d = try? enc.encode(Store(active: active, collection: collection)) else { return }
        let dir = URL(fileURLWithPath: path).deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? d.write(to: URL(fileURLWithPath: path))
    }
}

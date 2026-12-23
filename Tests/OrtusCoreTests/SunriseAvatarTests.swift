import OrtusCore

struct SunriseAvatarTests {
    func everyoneKeepsTheirOwnSunrise() {
        func drawn(_ name: String) -> String { String(SunriseAvatar(name: name).cells.map(\.rawValue)) }
        // Pinned: a change here gives everybody a new avatar.
        expect(String(drawn("Maya Chen").dropFirst(26 * 12).prefix(26)) == "iiSSSSSSSSSSiiiiiiiiiiiiii")
        expect(drawn("Maya Chen") == drawn("  maya chen "))

        let first = ["Maya", "Tom", "Priya", "Sam", "Nina", "Omar", "Ken", "Zoe", "Jack", "Ada", "李", "Søren", ""]
        let last = ["Chen", "Price", "Nair", "Cole", "Berg", "Said", "Ito", "Park", "Moss", "Obi", "明", "Ærø"]
        let everyone = first.flatMap { a in last.map { drawn("\(a) \($0)") } }
        expect(everyone.allSatisfy { $0.count == 676 && $0.filter { $0 == "S" }.count >= 30 }) // the sun always shows
        expect(Set(everyone).count >= everyone.count * 97 / 100)
    }
}

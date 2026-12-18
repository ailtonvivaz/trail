import CoreGraphics
import CoreText
import Testing
@testable import TrailMedia

/// A caption that does not fit two lines, said in several: what each one says and when.
@Suite("Video caption parts")
struct VideoCaptionPartsTests {
    static let account = "Conta Example, Inicie a sessão para acessar seus dados na nuvem, a loja de apps, serviços e mais. Botão"
    private static var layout: VideoCaptionStrips.Layout { .init(canvas: CGSize(width: 1_206, height: 2_622)) }

    private static func parts(_ text: String, start: Double = 0, end: Double, wholeEnd: Double? = nil) -> [VideoCaption] {
        VideoCaptionParts.parts(of: VideoCaption(text: text, start: start, end: end, wholeEnd: wholeEnd), layout: layout)
    }

    @Test("a caption that fits stays one, at its own times")
    func fits() {
        #expect(Self.parts("Geral, Botão", start: 1, end: 2) == [VideoCaption(text: "Geral, Botão", start: 1, end: 2)])
    }

    @Test("every word is kept, in order, each part within two lines", arguments: [
        account,
        String(repeating: "Toque duas vezes para abrir o cartão de embarque. ", count: 12),
        "Uma frase longa sem pausa nenhuma que continua até passar do que cabe nas duas linhas da faixa desenhada",
    ])
    func keepsEveryWord(text: String) {
        let texts = VideoCaptionParts.split(text, layout: Self.layout)
        #expect(texts.count > 1)
        #expect(texts.flatMap { $0.split(separator: " ") } == text.split(separator: " "))
        for part in texts {
            #expect(Self.layout.lines(part).count <= VideoCaptionStrips.maximumLines, "\(part)")
        }
    }

    @Test("the parts are even: the last one is not a stray word")
    func even() {
        // One word more than two lines take, so filling the first part would leave it alone.
        var words: [String] = []
        while Self.layout.lines(words.joined(separator: " ")).count <= VideoCaptionStrips.maximumLines { words.append("palavra") }
        let texts = VideoCaptionParts.split(words.joined(separator: " "), layout: Self.layout)
        #expect(texts.count == 2)
        let counts = texts.map { $0.split(separator: " ").count }
        #expect(abs(counts[0] - counts[1]) <= 1, "\(counts)")
    }

    @Test("a part ends at a pause when one is near the middle")
    func breaksAtPause() {
        let texts = VideoCaptionParts.split(
            "Inicie a sessão para acessar seus dados na nuvem, depois toque duas vezes para abrir os serviços da conta",
            layout: Self.layout
        )
        #expect(texts.first == "Inicie a sessão para acessar seus dados na nuvem,")
    }

    @Test("text without spaces is split too, with nothing lost")
    func withoutSpaces() {
        for text in [
            String(repeating: "轻点两次以打开登机牌。", count: 10),
            String(repeating: "a1b2c3d4", count: 30),
        ] {
            let texts = VideoCaptionParts.split(text, layout: Self.layout)
            #expect(texts.count > 1)
            #expect(texts.joined() == text)
            #expect(texts.allSatisfy { Self.layout.lines($0).count <= VideoCaptionStrips.maximumLines })
        }
    }

    @Test("an announcement of any length is split without holding the export", .timeLimit(.minutes(1)))
    func veryLong() {
        let text = String(repeating: "palavra curta, ", count: 20_000)
        let texts = VideoCaptionParts.split(text, layout: Self.layout)
        #expect(texts.flatMap { $0.split(separator: " ") } == text.split(separator: " "))
    }

    @Test("a phrase said to its end shares its time by length, and the last part ends with the voice")
    func timesSharedByLength() throws {
        let parts = Self.parts(Self.account, start: 2, end: 10)
        #expect(parts.count > 1)
        #expect(parts.first?.start == 2)
        #expect(parts.last?.end == 10)
        for (part, next) in zip(parts, parts.dropFirst()) { #expect(part.end == next.start) }
        let total = Double(parts.reduce(0) { $0 + $1.text.count })
        for part in parts {
            #expect(abs((part.end - part.start) - 8 * Double(part.text.count) / total) < 0.001)
        }
    }

    @Test("a phrase cut short keeps the voice's pace, ends at the cut and leaves out what was never said")
    func cutShort() throws {
        let whole = Self.parts(Self.account, end: 8)
        let second = try #require(whole.dropFirst().first)
        // Cut while the first part is said, and one second into the second.
        #expect(Self.parts(Self.account, end: 1, wholeEnd: 8) == [VideoCaption(text: whole[0].text, start: 0, end: 1)])
        #expect(Self.parts(Self.account, end: second.start + 1, wholeEnd: 8) == [
            VideoCaption(text: whole[0].text, start: 0, end: second.start),
            VideoCaption(text: second.text, start: second.start, end: second.start + 1),
        ])
    }

    @Test("a part the voice only just reached before the cut does not flash")
    func cutJustAfterPart() throws {
        let whole = Self.parts(Self.account, end: 8)
        let second = try #require(whole.dropFirst().first)
        #expect(Self.parts(Self.account, end: second.start + 0.1, wholeEnd: 8) == [
            VideoCaption(text: whole[0].text, start: 0, end: second.start + 0.1),
        ])
    }
}

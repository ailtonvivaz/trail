# Pure functions

> Derived from refactor-tests (MIT, Copyright (c) 2026 Marek Kirejczyk); see `../LICENSE.txt`.

A **pure function** computes its output from its input alone: no I/O, no clock, no randomness, no
mutable state. In Trail: codecs and parsers (wire, H264, `adb`/`simctl`/`log` output), `*Presentation*`,
layout/transform (`DeviceFrameFit`, `ScreenCoordinateTransform`), filters (`LogsFilter`), policies,
`Codable` models. The test is a table of examples: this input gives this output.

## Rules

1. **Pure first.** Most of the implementation lives in pure functions, in every layer: domain, and
   helpers in providers, daemon, CLI, MCP and Desktop. Actors, `DeviceSession`, I/O and SwiftUI stay thin:
   they gather the input, call the pure function, and act on the output. Whatever would make the function
   impure (the time, an ID) comes in as an argument.
2. **Input, call, output.** Each test builds the input, calls the function once and compares the whole
   output: `#expect(f(input) == output)`. Input and expected output are written in the test, as literals.
3. **One example per test.** Each example differs from its neighbor in one visible point, and that is what
   the test is about. When the examples differ only in data, use `@Test(arguments:)` with a table of
   `(input, expected)` pairs — one pair per line, with a comment when the reason is not obvious.
4. **Tested directly**, in the module's own test file, not only through its callers.
5. **No heavy fixtures.** Large input (AX tree dump, log, PNG) only if the case requires it; otherwise the
   smallest literal that shows the case. A file fixture is read once (`static let`), never per test.

## Cases

For each non-trivial function, one test for each that applies:

- **Each branch**: one example per path.
- **Each boundary edge**: just inside, just outside, exactly on it.
- **Empty and full input**: empty string/array/dictionary, and one with every optional field filled in.
- **Values at the type's edge**: zero, negative, `Int.max`/overflow (`&+`), NaN/∞ in `Double`, long
  string, non-ASCII (emoji, accents, RTL), coordinate outside `0.0...1.0`.
- **Codec**: round trip `decode(encode(x)) == x` per value shape, plus known bytes (golden) for each
  wire version the code accepts, and one malformed payload per kind of error.

A trivial function (rename, getter, pass-through) does not need its own test.

## Speed

**Budget: 5 ms per test.** A pure function waits for nothing; above that there is hidden I/O (fixture read
per test, `Bundle`/`FileManager`, a huge `JSONEncoder`) or huge input: find out which.

## Names

- `@Suite("FunctionName")` or `@Suite("Type")` with a nested suite per function.
- `@Test("…")` names the example in a few words: `"A plain title"`, `"A title that ends in punctuation"`.

## Shape

```swift
@Suite("slugOf")
struct SlugOfTests {
    @Test("A plain title")
    func plainTitle() {
        #expect(slugOf("Show mileage as a chart") == "show-mileage-as-a-chart")
    }

    @Test("Punctuation is dropped", arguments: [
        ("Fix: plates!", "fix-plates"),
        ("Why?", "why"),
    ])
    func punctuation(title: String, slug: String) {
        #expect(slugOf(title) == slug)
    }
}
```

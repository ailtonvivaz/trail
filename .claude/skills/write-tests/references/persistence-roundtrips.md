# Persistence: file round trips

> Derived from refactor-tests ("database round trips"; MIT, Copyright (c) 2026 Marek Kirejczyk); see
> `../LICENSE.txt`.

Trail has no database: it persists to files (ownership registry, config, location/deep link libraries,
capture/crash stores, simulator profiles, the Desktop's `defaults`). A **round trip** proves that a store
keeps data faithfully: write through the store, read back through the same store (a new instance over the
same folder), compare with the item.

## Rules

1. **Short.** Build the item, write, read back, compare in full: 2 to 4 lines in the `@Test`.
2. **Simple store.** The store puts data in and takes data out. Filtering, state changes and decisions
   stay in the service, tested with fakes. Field mapping/format migration written in Swift becomes a pure
   function with its own test, moved without changes. (No backward compatibility before launch: an old
   format gets no case.) Exception: **atomicity/locking** (atomic write, `flock`, cross-process lock of the
   registry) is a guarantee of the store; each guarantee has a test named after it: `"A write sees what is
   stored"`, `"Two claims at once leave one owner"`. The decision made under the lock is a pure function.
3. **Whole value.** `#expect(try reopened.item(id) == item)`.
4. **One example per test.** Each item differs in one visible point: optionals all nil vs all filled,
   empty list vs full, value at the edge.
5. **Own folder per test.** Each test creates its own temporary directory
   (`FileManager.default.temporaryDirectory` + UUID) and removes it at the end; never
   `~/Library/Application Support/Trail*`, never a fixed shared folder. With that the suite does not need
   `.serialized`.
6. **The fake too.** When the store has an in-memory fake for services, the same list of cases runs
   against both (`@Test(arguments: [StoreKind.file, .memory])`). A case the fake fails is a fake to fix.
7. **Read with a new instance.** The read uses a freshly opened store over the same folder, otherwise the
   test proves only the in-memory cache.

## Cases

For each store method, one test for each that applies:

- **Each shape of the item**: optionals all filled and all nil, collections empty and full, each enum case
  that a later read uses.
- **Each way of reading**: by each key the store looks up.
- **Missing item**: unknown key returns `nil`/empty list; nonexistent folder.
- **Corrupted/partial file**: what the store does (typed error or starting over) — and the log, if
  best-effort.
- **Each lock/atomicity guarantee**: a write sees what is stored, a write that changes nothing does not
  write, two simultaneous writes apply one after the other (order by barrier, never sleep).

## Speed

**Budget: 50 ms per test.** Common causes: many writes where one proves the point; unnecessary `fsync` in
a loop; sleep in a lock test (use a barrier/continuation); large fixture copied per test (copy only the
minimum).

## Names

- `@Suite("Store type")`, nested suite `"<entity> round trip"`.
- `@Test` names the item: `"A new location"`, `"A route with every optional field empty"`.

## Shape

```swift
@Suite("Location library store")
struct LocationLibraryStoreTests {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)

    @Test("A saved place with every optional field set")
    func fullPlace() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try LocationLibraryStore(folder: folder).save(Self.fullPlace)
        #expect(try LocationLibraryStore(folder: folder).places() == [Self.fullPlace])
    }
}
```

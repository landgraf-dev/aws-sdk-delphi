# Fix: stack overflow in TPartialWrapperStream (multipart upload crash)

File: `Source\Core\AWS.Util.PartialWrapperStream.pas`
Branch: `Fix-to-PartialWrapperStream`

## In short

Every S3 multipart upload crashes the program. `UploadPart` never sends a single byte: it runs out of stack first.

The cause is two small mistakes in `TPartialWrapperStream`. Each one makes a method call itself forever. Two one-word changes fix it.

## What TPartialWrapperStream does

A multipart upload sends a big file in pieces ("parts"). The caller hands `UploadPart` the whole file stream, plus a part size. The SDK wraps that stream in a `TPartialWrapperStream`, which acts as a window: it shows only the bytes of this one part, starting at the stream's current position.

To do that, the window has its own versions of two basic stream methods:

- `GetSize`: how big is the window? (The part size, or less at the end of the file.)
- `Seek`: move to a position inside the window. Reading uses this too, to work out how many bytes are left. So every `Read` also calls `Seek`.

Both methods are broken.

## Bug 1: GetSize calls itself

```pascal
Result := (inherited Size) - FInitialPosition;
```

The idea was "ask the parent class for the size of the real stream". But `Size` is a property, and reading it always calls the virtual `GetSize` method. Virtual means the call goes to the most derived class, which is `TPartialWrapperStream.GetSize`: this same method. Writing `inherited` in front of a property doesn't change that.

So `GetSize` calls `GetSize`, which calls `GetSize`, and so on, until the stack runs out.

**Fix:** call the parent's method directly, not the property:

```pascal
Result := (inherited GetSize) - FInitialPosition;
```

## Bug 2: Seek calls itself

```pascal
Result := inherited Seek(Pos, soFromBeginning);
```

`TStream` has two `Seek` methods:

- the modern one: `Seek(Offset: Int64; Origin: TSeekOrigin)`
- an old 32-bit one, kept for compatibility: `Seek(Offset: Longint; Origin: Word)`

`soFromBeginning` is an old-style `Word` constant, so the compiler picks the old 32-bit `Seek`. That old method does nothing itself: it passes the call on to the modern `Seek`, which is virtual. So it lands in `TPartialWrapperStream.Seek` again: the method we started in. Again, it loops until the stack runs out.

**Fix:** use the modern constant, `soBeginning`. It is a `TSeekOrigin`, so the compiler picks the modern `Seek`, and `inherited` goes straight to the parent class:

```pascal
Result := inherited Seek(Pos, soBeginning);
```

## Why both fixes are needed

The test app shows that each fix covers a different path:

| Check | No fix | GetSize fix only | Both fixes |
|---|---|---|---|
| Size | stack overflow | OK | OK |
| Seek | stack overflow | stack overflow | OK |
| Read | stack overflow | stack overflow | OK |
| UploadPart to MinIO | process crashes | process crashes | OK |

`UploadPart` uses the window's size and reads from it, so it needs both fixes.

## The test app

`Test\PartialWrapperStreamTest.dproj` is a console app. Build it as Debug, Win32. It compiles the SDK units straight from this repo's `Source` folder, so it always tests the code on the current branch.

```
PartialWrapperStreamTest.exe
PartialWrapperStreamTest.exe http://localhost:9000 <AccessKey> <SecretKey> <Bucket> [Region]
```

- **With no arguments,** it runs three offline checks on a small in-memory stream: Size, Seek and Read. No server is needed.
- **With server details,** it also uploads a 6 MiB file to an S3-compatible server (for example MinIO) in two parts. Then it downloads the file, compares it byte for byte, and deletes it. The bucket must already exist. The region defaults to `us-east-1`.
- **Separate processes:** each check runs in its own child process. A stack overflow doesn't always raise a clean exception; often the process just dies. The upload, for example, dies with an access violation. A separate process lets the test report that as `CRASHED` and still run the other checks.
- **Exit code:** 0 means everything passed, 1 means a check failed.

**Output without the fix:**

```
TPartialWrapperStream.Size ... FAILED
    EStackOverflow: Stack overflow
TPartialWrapperStream.Seek ... FAILED
    EStackOverflow: Stack overflow
TPartialWrapperStream.Read ... FAILED
    EStackOverflow: Stack overflow
UploadPart (2 part upload to http://localhost:9000) ... CRASHED
    process died (exit code $C0000005)
```

**Output with the fix:**

```
TPartialWrapperStream.Size ... OK
TPartialWrapperStream.Seek ... OK
TPartialWrapperStream.Read ... OK
UploadPart (2 part upload to http://localhost:9000) ... OK
```

If the upload crashes before it reaches the abort step, the server keeps an unfinished multipart upload. MinIO cleans these up on its own after a while.

## Other problems found nearby (not fixed on this branch)

- **Seeking from the end uses the wrong position.** In `TPartialWrapperStream.Seek`, the `soEnd` case is
  `Pos := BasePos + FPartSize + Offset;`. It should start from the window's start, `FInitialPosition`, not the current position `BasePos`. Nothing in the upload path seeks from the end, so this doesn't cause the crash.
- **`DisablePayloadSigning` must be set.** In `AWS.S3.Transform.UploadPartRequestMarshaller.pas`, `Request.DisablePayloadSigning := PublicRequest.DisablePayloadSigning;` copies a nullable value into a plain Boolean. If the caller never set it, this raises "Nullable: Cannot convert SNull into Boolean". The workaround is to set `Req.DisablePayloadSigning := False` on every `TUploadPartRequest`; the test app does this.
- **`DisableMD5Stream` is read wrongly.** In the same marshaller, `DisableMD5 := PublicRequest.DisableMD5Stream.HasValue;` uses `HasValue` where `Value` was surely meant. Setting `DisableMD5Stream := False` turns the MD5 stream off.

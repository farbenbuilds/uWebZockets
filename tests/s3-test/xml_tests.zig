//! Exercise the same bounded XML interface used by the S3 worker.

const std = @import("std");
const xml = @import("test_support").public_api.s3.xml;
const testing = std.testing;

const declaration = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n";
const namespace = " xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\"";

test "s3: xml errors retain only selected fields in caller storage" {
    const body = declaration ++ "<Error" ++ namespace ++ ">" ++
        "<Code>RequestTimeTooSkewed</Code><Message>Ignore &amp; discard</Message>" ++
        "<Resource>/private</Resource><RequestTime>2017-02-01T12:00:00Z</RequestTime>" ++
        "<ServerTime>2017-02-01T12:20:00Z</ServerTime><MaxAllowedSkewMilliseconds>" ++
        "900000</MaxAllowedSkewMilliseconds><RequestId>ABC&#49;&#x32;</RequestId>" ++
        "<Region>us-east-1</Region><HostId>abc==</HostId></Error>\n";
    var text: [64]u8 = @splat(0);
    const parsed = try xml.parse_error(body, &text);
    try testing.expectEqualStrings("RequestTimeTooSkewed", parsed.code);
    try testing.expectEqualStrings("ABC12", parsed.request_id);
    try testing.expectEqualStrings("us-east-1", parsed.region);
    try testing.expectEqualStrings("RequestTimeTooSkewedABC12us-east-1", std.mem.sliceTo(&text, 0));
    @memset(&text, 'x');
    try testing.expectEqualStrings("xxxxx", parsed.request_id);
}

test "s3: xml error reader accepts the minimal shape and MinIO fields" {
    const body = "<?xml version='1.0' encoding='utf-8' standalone='yes'?>\n" ++
        "<Error><Code>NoSuchKey</Code><BucketName>storage</BucketName>" ++
        "<Key>key</Key><Message>missing</Message><Resource>/storage/key</Resource>" ++
        "<HostId/></Error>";
    var text: [9]u8 = undefined;
    const parsed = try xml.parse_error(body, &text);
    try testing.expectEqualStrings("NoSuchKey", parsed.code);
    try testing.expectEqualStrings("", parsed.request_id);
    try testing.expectEqualStrings("", parsed.region);
    try testing.expectError(error.BufferTooSmall, xml.parse_error(body, text[0..8]));
}

test "s3: xml ignores MinIO range details without discarding the error code" {
    const body = "<Error><Code>InvalidRange</Code><RequestId>AF2</RequestId>" ++
        "<ActualObjectSize>5</ActualObjectSize>" ++
        "<RangeRequested>bytes=23-24</RangeRequested></Error>";
    var text: [15]u8 = undefined;
    const parsed = try xml.parse_error(body, &text);
    try testing.expectEqualStrings("InvalidRange", parsed.code);
    try testing.expectEqualStrings("AF2", parsed.request_id);
}

test "s3: xml rejects malformed declarations, tags, entities and unexpected nesting" {
    var text: [256]u8 = undefined;
    const valid = "<Error><Code>NoSuchBucket</Code></Error>";
    const invalid = [_][]const u8{
        "",
        "<Error/>",
        "<Error><Code></Code></Error>",
        "<Error><Code/></Error>",
        "<Error><Code>Bad</Code><Code>Worse</Code></Error>",
        "<Error><Message>Bad</Message></Error>",
        "<Error><Code>Bad</Code><RequestId/><RequestId/></Error>",
        "<Error><Code>Bad</Code><Key><Code>Nested</Code></Key></Error>",
        "<Error><Code><Code>Nested</Code></Code></Error>",
        "<Error><Code>Bad</Code><Contents/></Error>",
        "<Error><Code>Bad</Code></Other>",
        "<Error><Code>Bad</Code >",
        "<Error><Code>Bad</code></Error>",
        "<Error>text<Code>Bad</Code></Error>",
        "<Error x='0'><Code>Bad</Code></Error>",
        "<Error xmlns='wrong'><Code>Bad</Code></Error>",
        "<Error><Code x='0'>Bad</Code></Error>",
        "<Error><Code>Bad</Code><Message>]]></Message></Error>",
        "<Error><Code>Bad</Code><Message>&x;</Message></Error>",
        "<Error><Code>Bad</Code><Message>\x00</Message></Error>",
        "<Error><Code>Bad</Code><Message>\xFF</Message></Error>",
        "<Error><Code>Bad</Code><Message>\u{FFFE}</Message></Error>",
        "<Error><Code>Bad</Code><Message><![CDATA[hi]]></Message></Error>",
        "<!DOCTYPE Error [<!ENTITY x 'test'>]>" ++ valid,
        "<?xml version='1.1'?>" ++ valid,
        "<?xml encoding='UTF-8'?>" ++ valid,
        "<?xml version='1.0' encoding='latin1'?>" ++ valid,
        "<?xml version='1.0'version='1.0'?>" ++ valid,
        "<?xml version='1.0'" ++ valid,
        "<?bad?>" ++ valid,
        declaration ++ declaration ++ valid,
        valid ++ "text",
        valid ++ valid,
        valid ++ "<",
    };
    for (invalid) |body| try testing.expectError(error.InvalidXml, xml.parse_error(body, &text));

    const entities = [_][]const u8{
        "&",     "&lt",      "&#;",      "&#x;",       "&#0;",
        "&#1;",  "&#xD800;", "&#xFFFE;", "&#x110000;", "&#4294967299;",
        "&#-4;", "&#x2_0;",  "&#x+20;",  "&#_20;",     "&custom;",
    };
    for (entities) |entity| {
        var body: [128]u8 = undefined;
        const bytes = try std.fmt.bufPrint(&body, "<Error><Code>{s}</Code></Error>", .{entity});
        try testing.expectError(error.InvalidXml, xml.parse_error(bytes, &text));
    }
}

test "s3: xml enforces document, text and output bounds without partial results" {
    var text: [256]u8 = undefined;
    var document: [65537]u8 = @splat(' ');
    const valid = "<Error><Code>SlowDown</Code></Error>";
    @memcpy(document[0..valid.len], valid);
    try testing.expectError(error.XmlTooLarge, xml.parse_error(&document, &text));
    const parsed = try xml.parse_error(document[0..65536], &text);
    try testing.expectEqualStrings("SlowDown", parsed.code);
    const oversized: [129]u8 = @splat('Z');
    const body = "<Error><Code>Bad</Code><RequestId>" ++ oversized ++ "</RequestId></Error>";
    try testing.expectError(error.XmlTooLarge, xml.parse_error(body, &text));
    try testing.expectEqualSlices(u8, &.{ 0, 0, 0 }, text[0..3]);
    const ignored: [4097]u8 = @splat('z');
    const large = "<Error><Code>Bad</Code><Message>" ++ ignored ++ "</Message></Error>";
    try testing.expectError(error.XmlTooLarge, xml.parse_error(large, &text));
}

const list_start = "<ListBucketResult" ++ namespace ++ ">";
const list_end = "</ListBucketResult>";
const finished = "<IsTruncated>false</IsTruncated>";
const truncated = "<IsTruncated>true</IsTruncated>";
const entry = "<Contents><Key>file</Key><Size>5</Size><ETag>abc</ETag></Contents>";

test "s3: xml decodes a paginated list with optional S3 object metadata" {
    const body = "\u{feff}" ++ declaration ++ list_start ++
        "<Name>demo</Name><Prefix>a&amp;b/</Prefix><KeyCount>2</KeyCount><MaxKeys>2</MaxKeys>" ++
        "<ContinuationToken>requested</ContinuationToken><StartAfter/>" ++ truncated ++
        "<Contents><Key>a&amp;b/test&#x2f;&#x03C0; &lt;tag&gt; &apos;a&apos; \r\n&#13;</Key>" ++
        "<LastModified>2020-01-01T00:00:00Z</LastModified><ETag>&quot;abc&quot;</ETag>" ++
        "<Size>18446744073709551615</Size><StorageClass>STANDARD</StorageClass>" ++
        "<Owner><ID>id</ID><DisplayName>example</DisplayName></Owner>" ++
        "<RestoreStatus><IsRestoreInProgress>false</IsRestoreInProgress>" ++
        "<RestoreExpiryDate>2021-04-12</RestoreExpiryDate></RestoreStatus>" ++
        "<ChecksumAlgorithm>SHA256</ChecksumAlgorithm>" ++
        "<ChecksumAlgorithm>CRC32</ChecksumAlgorithm>" ++
        "<ChecksumType>FULL_OBJECT</ChecksumType></Contents>\n" ++
        "<Contents><Size>0</Size><Key>a&amp;b/</Key></Contents>" ++
        "<NextContinuationToken>opaque+/==&amp;</NextContinuationToken>" ++ list_end;
    var text: [128]u8 = undefined;
    var entries: [2]xml.Entry = undefined;
    const page = try xml.parse_list(body, &text, &entries, 2);
    try testing.expectEqualStrings("a&b/", page.prefix);
    try testing.expectEqual(@as(usize, 2), page.entries.len);
    try testing.expect(page.entries.ptr == &entries);
    try testing.expectEqualStrings("a&b/test/\u{03C0} <tag> 'a' \n\r", page.entries[0].key);
    try testing.expectEqualStrings("\"abc\"", page.entries[0].etag);
    try testing.expectEqual(std.math.maxInt(u64), page.entries[0].size);
    try testing.expectEqualStrings("a&b/", page.entries[1].key);
    try testing.expectEqualStrings("", page.entries[1].etag);
    try testing.expectEqual(@as(u64, 0), page.entries[1].size);
    try testing.expect(page.is_truncated);
    try testing.expectEqualStrings("opaque+/==&", page.next_continuation_token.?);
}

test "s3: xml accepts empty optional elements on the final MinIO page" {
    const body = list_start ++ "<Name>demo</Name><Prefix /><KeyCount>0</KeyCount>" ++
        "<MaxKeys>1000</MaxKeys><Delimiter></Delimiter><EncodingType/>" ++
        "<NextContinuationToken></NextContinuationToken><ContinuationToken/>" ++
        finished ++ list_end;
    const page = try xml.parse_list(body, &.{}, &.{}, 1000);
    try testing.expectEqualStrings("", page.prefix);
    try testing.expectEqual(@as(usize, 0), page.entries.len);
    try testing.expect(!page.is_truncated);
    try testing.expect(page.next_continuation_token == null);
}

test "s3: xml listing rejects inconsistent pagination and misplaced fields" {
    const invalid = [_][]const u8{
        list_start ++ list_end,
        list_start ++ "<IsTruncated>True</IsTruncated>" ++ list_end,
        list_start ++ finished ++ finished ++ list_end,
        list_start ++ truncated ++ list_end,
        list_start ++ truncated ++ "<NextContinuationToken/>" ++ list_end,
        list_start ++ finished ++ "<NextContinuationToken>x</NextContinuationToken>" ++ list_end,
        list_start ++ finished ++ "<KeyCount>1</KeyCount>" ++ list_end,
        list_start ++ finished ++ "<MaxKeys>0</MaxKeys>" ++ list_end,
        list_start ++ finished ++ "<MaxKeys>1</MaxKeys>" ++ entry ++ entry ++ list_end,
        list_start ++ finished ++ "<KeyCount>+1</KeyCount>" ++ entry ++ list_end,
        list_start ++ finished ++ "<Delimiter>/</Delimiter>" ++ list_end,
        list_start ++ finished ++ "<EncodingType>url</EncodingType>" ++ list_end,
        list_start ++ finished ++
            "<CommonPrefixes><Prefix>a/</Prefix></CommonPrefixes>" ++ list_end,
        list_start ++ finished ++ "<Key>outside</Key>" ++ list_end,
        list_start ++ finished ++ "<Contents/>" ++ list_end,
        list_start ++ finished ++ "<Contents><Size>1</Size></Contents>" ++ list_end,
        list_start ++ finished ++ "<Contents><Key>abc</Key></Contents>" ++ list_end,
        list_start ++ finished ++ "<Contents><Key/><Size>0</Size></Contents>" ++ list_end,
        list_start ++ finished ++ "<Contents><Key><Key>a</Key></Key></Contents>" ++ list_end,
        list_start ++ finished ++ entry ++ "<Contents>" ++ entry ++ "</Contents>" ++ list_end,
        list_start ++ finished ++ entry ++ list_end ++ "<Extra/>",
    };
    var entries: [2]xml.Entry = undefined;
    var text: [256]u8 = undefined;
    for (invalid) |body| {
        try testing.expectError(error.InvalidXml, xml.parse_list(body, &text, &entries, 2));
    }

    const bad_fields = [_][]const u8{
        "<Key>again</Key>",
        "<Size>42</Size>",
        "<ETag>a&#13;b</ETag>",
        "<Owner><Size>bad</Size></Owner>",
        "<Owner><ID>x</ID><ID>y</ID></Owner>",
        "<RestoreStatus><ID>bad</ID></RestoreStatus>",
        "<RestoreStatus><IsRestoreInProgress>invalid</IsRestoreInProgress></RestoreStatus>",
    };
    for (bad_fields) |field| {
        var body: [512]u8 = undefined;
        const format = list_start ++ finished ++
            "<Contents><Key>k</Key><Size>1</Size>{s}</Contents>" ++ list_end;
        const bytes = try std.fmt.bufPrint(&body, format, .{field});
        try testing.expectError(error.InvalidXml, xml.parse_list(bytes, &text, &entries, 2));
    }
    const sizes = [_][]const u8{ "-1", "+1", "", "5_0", "0x01", "18446744073709551616" };
    for (sizes) |size| {
        var body: [256]u8 = undefined;
        const format = list_start ++ finished ++
            "<Contents><Key>k</Key><Size>{s}</Size></Contents>" ++ list_end;
        const bytes = try std.fmt.bufPrint(&body, format, .{size});
        try testing.expectError(error.InvalidXml, xml.parse_list(bytes, &text, &entries, 2));
    }
}

test "s3: xml enforces list quotas and clears failed partial output" {
    const body = list_start ++ finished ++ entry ++ entry ++ list_end;
    var entries: [2]xml.Entry = undefined;
    var text: [4096]u8 = undefined;
    try testing.expectError(error.XmlTooLarge, xml.parse_list(body, &text, &entries, 1));
    try testing.expectEqualStrings("", entries[0].key);
    try testing.expectEqualStrings("", entries[0].etag);
    try testing.expectEqual(@as(u64, 0), entries[0].size);
    try testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0, 0, 0, 0 }, text[0..7]);
    try testing.expectError(error.XmlTooLarge, xml.parse_list(body, &text, &entries, 0));
    try testing.expectError(error.XmlTooLarge, xml.parse_list(body, &text, &entries, 1001));
    const over_request = list_start ++ finished ++ "<MaxKeys>3</MaxKeys>" ++ list_end;
    try testing.expectError(error.XmlTooLarge, xml.parse_list(over_request, &text, &entries, 2));
    try testing.expectError(error.BufferTooSmall, xml.parse_list(body, &text, entries[0..1], 2));
    try testing.expectError(error.BufferTooSmall, xml.parse_list(body, text[0..13], &entries, 2));
    _ = try xml.parse_list(body, text[0..14], &entries, 2);

    const key: [xml.max_key_bytes]u8 = @splat('k');
    const token: [xml.max_token_bytes]u8 = @splat('t');
    const etag: [xml.max_etag_bytes]u8 = @splat('e');
    const open = list_start ++ truncated ++ "<Contents><Key>";
    const middle = "</Key><Size>2</Size><ETag>";
    const end = "</ETag></Contents><NextContinuationToken>";
    const close = "</NextContinuationToken>" ++ list_end;
    const exact = open ++ key ++ middle ++ etag ++ end ++ token ++ close;
    const page = try xml.parse_list(exact, &text, &entries, 1);
    try testing.expectEqualStrings(&key, page.entries[0].key);
    try testing.expectEqualStrings(&etag, page.entries[0].etag);
    try testing.expectEqualStrings(&token, page.next_continuation_token.?);
    const oversized = [_][]const u8{
        open ++ key ++ "k" ++ middle ++ "e" ++ end ++ "t" ++ close,
        open ++ "k" ++ middle ++ etag ++ "e" ++ end ++ "t" ++ close,
        open ++ "k" ++ middle ++ "e" ++ end ++ token ++ "t" ++ close,
    };
    for (oversized) |bytes| {
        try testing.expectError(error.XmlTooLarge, xml.parse_list(bytes, &text, &entries, 1));
    }
}

const create_start = "<InitiateMultipartUploadResult" ++ namespace ++ ">";
const create_end = "</InitiateMultipartUploadResult>";
const copy_start = "<CopyObjectResult>";
const copy_end = "</CopyObjectResult>";
const complete_start = "<CompleteMultipartUploadResult" ++ namespace ++ ">";
const complete_end = "</CompleteMultipartUploadResult>";
const object = "<Bucket>demo</Bucket><Key>demo/key&amp;.bin</Key>";
const checksum = "<ChecksumSHA256>c2hhMjU2</ChecksumSHA256>" ++
    "<ChecksumType>FULL_OBJECT</ChecksumType>";

test "s3: xml extracts upload ids and exact etags from multipart and copy results" {
    var text: [64]u8 = undefined;
    const create = declaration ++ create_start ++ object ++
        "<UploadId>test+/&amp;==</UploadId>" ++ create_end;
    const id = try xml.parse_create(create, &text);
    try testing.expectEqualStrings("test+/&==", id);
    try testing.expect(id.ptr == &text);

    const copy = declaration ++ copy_start ++
        "<LastModified>2023-01-01T00:00:00Z</LastModified>" ++
        "<ETag>&quot;copied&quot;</ETag>" ++ checksum ++ copy_end;
    const copied = try xml.parse_copy(copy, &text);
    try testing.expectEqualStrings("\"copied\"", copied);
    try testing.expect(copied.ptr == &text);

    const complete = " \r\n\t" ++ declaration ++ complete_start ++
        "<Location>https://bucket.example.test/a+b</Location>" ++ object ++
        "<ETag>\"multipart-2\"</ETag>" ++ checksum ++ complete_end ++ " \r\n";
    const etag = try xml.parse_complete(complete, &text);
    try testing.expectEqualStrings("\"multipart-2\"", etag);
    try testing.expect(etag.ptr == &text);
}

test "s3: xml recognizes error bodies embedded in 200 copy and completion responses" {
    const body = "\n \t" ++ declaration ++
        "<Error><Code>SlowDown</Code><RequestId>id</RequestId></Error>";
    var text: [64]u8 = undefined;
    try testing.expectError(error.EmbeddedError, xml.parse_copy(body, &text));
    try testing.expectError(error.EmbeddedError, xml.parse_complete(body, &text));
    const result = try xml.parse_error(body, &text);
    try testing.expectEqualStrings("SlowDown", result.code);
    try testing.expectEqualStrings("id", result.request_id);
}

test "s3: xml rejects misplaced, missing, repeated or malformed multipart result fields" {
    var text: [64]u8 = undefined;
    const invalid_create = [_][]const u8{
        create_start ++ object ++ create_end,
        create_start ++ "<UploadId/><UploadId>x</UploadId>" ++ create_end,
        create_start ++ "<UploadId></UploadId>" ++ create_end,
        create_start ++ "<UploadId>a&#13;bc</UploadId>" ++ create_end,
        create_start ++ "<ETag>x</ETag><UploadId>x</UploadId>" ++ create_end,
        create_start ++ "<UploadId>abc</UploadId>" ++ copy_end,
    };
    for (invalid_create) |bytes| {
        try testing.expectError(error.InvalidXml, xml.parse_create(bytes, &text));
    }
    const invalid_copy = [_][]const u8{
        copy_start ++ copy_end,
        copy_start ++ "<ETag/>" ++ copy_end,
        copy_start ++ "<ETag>abc</ETag><Key>x</Key>" ++ copy_end,
        copy_start ++ "<ETag>abc</ETag><ETag>y</ETag>" ++ copy_end,
        copy_start ++ "<ETag>abc</ETag><Error><Code>Boom</Code></Error>" ++ copy_end,
        complete_start ++ "<ETag>abc</ETag>" ++ complete_end,
    };
    for (invalid_copy) |bytes| {
        try testing.expectError(error.InvalidXml, xml.parse_copy(bytes, &text));
    }
    const invalid_complete = [_][]const u8{
        complete_start ++ object ++ complete_end,
        complete_start ++ "<ETag>\n</ETag>" ++ complete_end,
        complete_start ++ "<ETag>abc</ETag><LastModified/>" ++ complete_end,
        complete_start ++ "<ETag>abc</ETag><Location><ETag>x</ETag></Location>" ++ complete_end,
        complete_start ++ "<ETag>abc</ETag>" ++ complete_end ++ "<Error/>",
    };
    for (invalid_complete) |bytes| {
        try testing.expectError(error.InvalidXml, xml.parse_complete(bytes, &text));
    }
}

test "s3: xml enforces multipart response field quotas" {
    var text: [2048]u8 = undefined;
    const id: [xml.max_upload_id_bytes]u8 = @splat('i');
    const create = create_start ++ "<UploadId>" ++ id ++ "</UploadId>" ++ create_end;
    try testing.expectEqualStrings(&id, try xml.parse_create(create, &text));
    try testing.expectError(error.BufferTooSmall, xml.parse_create(create, text[0 .. id.len - 1]));
    const over_id = create_start ++ "<UploadId>" ++ id ++ "x</UploadId>" ++ create_end;
    try testing.expectError(error.XmlTooLarge, xml.parse_create(over_id, &text));
    const tag: [xml.max_etag_bytes]u8 = @splat('e');
    const complete = complete_start ++ "<ETag>" ++ tag ++ "</ETag>" ++ complete_end;
    try testing.expectEqualStrings(&tag, try xml.parse_complete(complete, &text));
    const over_tag = copy_start ++ "<ETag>" ++ tag ++ "x</ETag>" ++ copy_end;
    try testing.expectError(error.XmlTooLarge, xml.parse_copy(over_tag, &text));
}

test "s3: xml completion writer preserves order, gaps and escaped etags" {
    const parts = [_]xml.Part{
        .{ .number = 1, .etag = "\"a&<b>'\"" },
        .{ .number = xml.max_parts, .etag = "second" },
    };
    const expected = "<CompleteMultipartUpload>" ++
        "<Part><PartNumber>1</PartNumber><ETag>&quot;a&amp;&lt;b&gt;&apos;&quot;</ETag></Part>" ++
        "<Part><PartNumber>10000</PartNumber><ETag>second</ETag></Part>" ++
        "</CompleteMultipartUpload>";
    var output: [expected.len]u8 = @splat('x');
    const short = output[0 .. expected.len - 1];
    try testing.expectError(error.BufferTooSmall, xml.write_complete(short, &parts));
    const unchanged: [expected.len]u8 = @splat('x');
    try testing.expectEqualSlices(u8, &unchanged, &output);
    const written = try xml.write_complete(&output, &parts);
    try testing.expectEqualStrings(expected, written);
    try testing.expect(written.ptr == &output);
}

test "s3: xml completion rejects invalid part lists before changing output" {
    const first: xml.Part = .{ .number = 1, .etag = "\"a\"" };
    const second: xml.Part = .{ .number = 2, .etag = "b" };
    const over: [xml.max_etag_bytes + 1]u8 = @splat('e');
    const bad_lists = [_][]const xml.Part{
        &.{},
        &.{ first, first },
        &.{ second, first },
        &.{.{ .number = 0, .etag = "a" }},
        &.{.{ .number = xml.max_parts + 1, .etag = "a" }},
        &.{ first, .{ .number = 3, .etag = "" } },
        &.{ first, .{ .number = 3, .etag = &over } },
        &.{ first, .{ .number = 3, .etag = "a\nb" } },
        &.{ first, .{ .number = 3, .etag = "\xFF" } },
    };
    var output: [512]u8 = @splat('x');
    const unchanged: [512]u8 = @splat('x');
    for (bad_lists) |parts| {
        try testing.expectError(error.InvalidPart, xml.write_complete(&output, parts));
        try testing.expectEqualSlices(u8, &unchanged, &output);
    }
    var excess: [xml.max_parts + 1]xml.Part = undefined;
    try testing.expectError(error.InvalidPart, xml.write_complete(&output, &excess));
}

test "s3: xml a full page fits with compact keys and bounded input" {
    var body: [64 * 1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&body);
    try writer.writeAll(list_start ++ "<KeyCount>1000</KeyCount>" ++ finished);
    for (0..1000) |key| {
        try writer.print("<Contents><Key>{d}</Key><Size>0</Size></Contents>", .{key});
    }
    try writer.writeAll(list_end);
    var entries: [1000]xml.Entry = undefined;
    var text: [3000]u8 = undefined;
    const page = try xml.parse_list(writer.buffered(), &text, &entries, 1000);
    try testing.expectEqual(@as(usize, 1000), page.entries.len);
    try testing.expectEqualStrings("0", page.entries[0].key);
    try testing.expectEqualStrings("999", page.entries[999].key);
}

test "s3: xml writes the full part count without growing caller buffers" {
    const parts = try testing.allocator.alloc(xml.Part, xml.max_parts);
    defer testing.allocator.free(parts);
    const output = try testing.allocator.alloc(u8, xml.max_parts * 64);
    defer testing.allocator.free(output);
    for (parts, 1..) |*part, number| {
        part.* = .{ .number = @intCast(number), .etag = "a" };
    }
    const body = try xml.write_complete(output, parts);
    const prefix = "<CompleteMultipartUpload><Part><PartNumber>1</PartNumber>";
    const suffix = "<PartNumber>10000</PartNumber><ETag>a</ETag></Part></CompleteMultipartUpload>";
    try testing.expect(std.mem.startsWith(u8, body, prefix));
    try testing.expect(std.mem.endsWith(u8, body, suffix));
    try testing.expectEqual(@as(usize, xml.max_parts), std.mem.count(u8, body, "<Part>"));
}

const s3 = @import("fuzz_support").fuzz_s3;

pub fn main() void {
    s3.check_xml("");
    for (s3.xml_seeds) |seed| s3.check_xml(seed);
    const oversized: [65537]u8 = @splat('&');
    s3.check_xml(&oversized);
    s3.check_xml("<ListBucketResult><IsTruncated>true</IsTruncated></ListBucketResult>");
}

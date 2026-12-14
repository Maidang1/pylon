//! Bedrock SigV4 for ConverseStream and ListFoundationModels.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Env = std.process.Environ.Map;
const Header = std.http.Header;
const S = []const u8;

const aws = @import("../../core/bedrock_endpoint.zig");
const value = aws.value;
const regionFromEnv = aws.regionFromEnv;
const validRegion = aws.validRegion;
pub const endpoint = aws.endpoint;

/// Only rewrite standard AWS runtime hosts. Gateways serve both operations
/// under their configured prefix, including the port and any path components.
pub fn catalogUrl(a: Allocator, base: S) !S {
    inline for (.{ "", "-fips" }) |variant| {
        if (std.mem.cutPrefix(u8, base, "https://bedrock-runtime" ++ variant ++ ".")) |suffix| {
            const region = std.mem.cutSuffix(u8, suffix, ".amazonaws.com") orelse std.mem.cutSuffix(u8, suffix, ".amazonaws.com.cn");
            if (region != null and validRegion(region.?))
                return a.print("https://bedrock" ++ variant ++ ".{s}/foundation-models", .{suffix});
        }
    }
    return a.print("{s}/foundation-models", .{base});
}

pub const Credentials = struct {
    access_key_id: S,
    secret_access_key: S,
    session_token: ?S = null,
    region: S = "us-east-1",

    /// Borrows the daemon's environment map. No secondary credential sources.
    pub fn fromEnv(env: ?*const Env) ?Credentials {
        return .{
            .access_key_id = value(env, "AWS_ACCESS_KEY_ID") orelse return null,
            .secret_access_key = value(env, "AWS_SECRET_ACCESS_KEY") orelse return null,
            .session_token = value(env, "AWS_SESSION_TOKEN"),
            .region = regionFromEnv(env),
        };
    }

    /// Compare the complete runtime base before mapping it to the control
    /// plane. An edited URL, even on the same host, cannot opt into SigV4.
    pub fn forCatalog(a: Allocator, env: ?*const Env, base: S) !?Credentials {
        const creds = fromEnv(env) orelse return null;
        const allowed = if (value(env, "AWS_ENDPOINT_URL_BEDROCK_RUNTIME")) |custom|
            std.mem.trimEnd(u8, custom, "/")
        else
            try endpoint(a, env);
        return if (std.mem.eql(u8, allowed, base)) creds else null;
    }
};

pub const Signed = struct {
    authorization: S,
    headers: []const Header,
};

pub fn sign(a: Allocator, io: std.Io, creds: Credentials, uri: std.Uri, payload: S) !Signed {
    return signAt(a, creds, uri, .{ .converse_stream = payload }, try nowSeconds(io));
}

pub fn signList(a: Allocator, io: std.Io, creds: Credentials, uri: std.Uri) !Signed {
    return signAt(a, creds, uri, .list_foundation_models, try nowSeconds(io));
}

fn nowSeconds(io: std.Io) !u64 {
    const now = std.Io.Clock.real.now(io).toSeconds();
    if (now < 0) return error.InvalidTimestamp;
    return @intCast(now);
}

fn timestamp(a: Allocator, seconds: u64) !S {
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = seconds };
    const day = epoch.getEpochDay().calculateYearDay();
    const date = day.calculateMonthDay();
    const time = epoch.getDaySeconds();
    return a.print("{d:0>4}{d:0>2}{d:0>2}T{d:0>2}{d:0>2}{d:0>2}Z", .{
        day.year,               @backingInt(date.month),   @as(u8, date.day_index) + 1,
        time.getHoursIntoDay(), time.getMinutesIntoHour(), time.getSecondsIntoMinute(),
    });
}

fn pathByte(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or std.mem.indexOfScalar(u8, "-_.~/", ch) != null;
}

fn sha256Hex(bytes: S) [64]u8 {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{});
    return std.fmt.bytesToHex(hash, .lower);
}

fn hmac(key: S, data: S) [32]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.auth.hmac.sha2.HmacSha256.create(&digest, data, key);
    return digest;
}

fn signature(a: Allocator, creds: Credentials, date: S, string_to_sign: S) ![64]u8 {
    const secret = try a.print("AWS4{s}", .{creds.secret_access_key});
    defer std.crypto.secureZero(u8, secret);
    var key = hmac(secret, date);
    defer std.crypto.secureZero(u8, &key);
    key = hmac(&key, creds.region);
    key = hmac(&key, "bedrock");
    key = hmac(&key, "aws4_request");
    return std.fmt.bytesToHex(hmac(&key, string_to_sign), .lower);
}

const Request = union(enum) { converse_stream: S, list_foundation_models };

fn signAt(a: Allocator, creds: Credentials, uri: std.Uri, request: Request, seconds: u64) !Signed {
    if (uri.host == null or uri.host.?.isEmpty() or uri.query != null or uri.fragment != null)
        return error.InvalidBedrockUri;
    if (!validRegion(creds.region)) return error.InvalidBedrockRegion;
    if (std.mem.indexOfAny(u8, creds.access_key_id, "\r\n") != null or
        std.mem.indexOfAny(u8, creds.session_token orelse "", "\r\n") != null)
        return error.InvalidBedrockCredentials;

    const amz_date = try timestamp(a, seconds);
    const date = amz_date[0..8];
    const post = request == .converse_stream;
    const base_names: S = if (post) "content-type;host;x-amz-date" else "host;x-amz-date";
    const names = if (creds.session_token != null) try a.print("{s};x-amz-security-token", .{base_names}) else base_names;
    var canonical = std.Io.Writer.Allocating.init(a);
    defer canonical.deinit();
    const w = &canonical.writer;
    try w.writeAll(if (post) "POST\n" else "GET\n");
    // Use the same path and authority formatters as std.http.Client. SigV4
    // encodes the wire path again, so e.g. a model's %3A becomes %253A.
    const path = try a.print("{f}", .{uri.fmt(.{ .path = true })});
    try std.Uri.Component.percentEncode(w, path, pathByte);
    try w.writeAll("\n\n");
    if (post) try w.writeAll("content-type:application/json\n");
    try w.print("host:{f}\nx-amz-date:{s}\n", .{
        uri.fmt(.{ .authority = true }), amz_date,
    });
    if (creds.session_token) |token| try w.print("x-amz-security-token:{s}\n", .{token});
    try w.print("\n{s}\n{s}", .{ names, sha256Hex(if (post) request.converse_stream else "") });

    const scope = try a.print("{s}/{s}/bedrock/aws4_request", .{ date, creds.region });
    const to_sign = try a.print("AWS4-HMAC-SHA256\n{s}\n{s}\n{s}", .{
        amz_date, scope, sha256Hex(canonical.written()),
    });
    const digest = try signature(a, creds, date, to_sign);
    const headers = try a.alloc(Header, if (creds.session_token != null) 3 else 2);
    headers[0] = .{ .name = "accept", .value = if (post) "application/vnd.amazon.eventstream" else "application/json" };
    headers[1] = .{ .name = "x-amz-date", .value = amz_date };
    if (creds.session_token) |token| headers[2] = .{ .name = "x-amz-security-token", .value = token };
    return .{
        .authorization = try a.print("AWS4-HMAC-SHA256 Credential={s}/{s}, SignedHeaders={s}, Signature={s}", .{
            creds.access_key_id, scope, names, digest,
        }),
        .headers = headers,
    };
}

test "Bedrock credentials borrow only nonempty daemon environment values and share the endpoint region" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = Env.init(t.allocator);
    defer env.deinit();
    try t.expect(Credentials.fromEnv(null) == null);
    try t.expectEqualStrings("https://bedrock-runtime.us-east-1.amazonaws.com", try endpoint(a, null));
    try env.put("AWS_PROFILE", "ignored");
    try env.put("AWS_SESSION_TOKEN", "");
    try env.put("AWS_SECRET_ACCESS_KEY", "test-secret-only");
    try t.expect(Credentials.fromEnv(&env) == null);
    try env.put("AWS_ACCESS_KEY_ID", "test-id");
    const defaults = Credentials.fromEnv(&env).?;
    try t.expect(defaults.session_token == null);
    try t.expectEqualStrings("us-east-1", defaults.region);
    try t.expect(defaults.access_key_id.ptr == env.get("AWS_ACCESS_KEY_ID").?.ptr);
    try t.expect(defaults.secret_access_key.ptr == env.get("AWS_SECRET_ACCESS_KEY").?.ptr);
    try env.put("AWS_DEFAULT_REGION", "eu-west-2");
    try env.put("AWS_REGION", "");
    try t.expectEqualStrings("eu-west-2", Credentials.fromEnv(&env).?.region);
    try t.expectEqualStrings("https://bedrock-runtime.eu-west-2.amazonaws.com", try endpoint(a, &env));
    try env.put("AWS_REGION", "us-gov-west-1");
    try env.put("AWS_SESSION_TOKEN", "test-token");
    const temporary = Credentials.fromEnv(&env).?;
    try t.expect(temporary.session_token.?.ptr == env.get("AWS_SESSION_TOKEN").?.ptr);
    try t.expectEqualStrings("us-gov-west-1", temporary.region);
    try t.expectEqualStrings("https://bedrock-runtime.us-gov-west-1.amazonaws.com", try endpoint(a, &env));
    try env.put("AWS_SECRET_ACCESS_KEY", "");
    try t.expect(Credentials.fromEnv(&env) == null);
    try env.put("AWS_REGION", "bad/region");
    try t.expectError(error.InvalidBedrockRegion, endpoint(a, &env));
}

// Independent known answers computed with Python's urllib.parse.quote, hashlib
// and hmac. The first case uses Prime's request path, body and signing instant.
test "Bedrock SigV4 signs an already escaped model id and sends only extra headers" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const creds: Credentials = .{ .access_key_id = "test-id", .secret_access_key = "test-secret-only" };
    const uri = try std.Uri.parse("https://bedrock-runtime.us-east-1.amazonaws.com/model/anthropic.claude-3-5-haiku-20241022-v1%3A0/converse-stream");
    const signed = try signAt(arena.allocator(), creds, uri, .{ .converse_stream = "{\"messages\":[]}" }, 1_440_938_160);
    try t.expectEqualStrings("AWS4-HMAC-SHA256 Credential=test-id/20150830/us-east-1/bedrock/aws4_request, " ++
        "SignedHeaders=content-type;host;x-amz-date, " ++
        "Signature=82b7f38c353de966ddaccae1f774800584419835aa624467154ea4363779a18c", signed.authorization);
    try t.expectEqual(2, signed.headers.len);
    try t.expectEqualStrings("accept", signed.headers[0].name);
    try t.expectEqualStrings("application/vnd.amazon.eventstream", signed.headers[0].value);
    try t.expectEqualStrings("x-amz-date", signed.headers[1].name);
    try t.expectEqualStrings("20150830T123600Z", signed.headers[1].value);
}

test "Bedrock SigV4 includes temporary token, port, gateway prefix and escaped ARN in the signature" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var env = Env.init(t.allocator);
    defer env.deinit();
    try env.put("AWS_ACCESS_KEY_ID", "test-id");
    try env.put("AWS_SECRET_ACCESS_KEY", "test-secret-only");
    try env.put("AWS_SESSION_TOKEN", "test/token+2024==");
    try env.put("AWS_REGION", "eu-west-2");
    const uri = try std.Uri.parse("http://127.0.0.1:9182/gateway/model/arn%3Aaws%3Abedrock%3Aeu-west-2%3A%3Afoundation-model%2Ftest-v1%3A0/converse-stream");
    const signed = try signAt(arena.allocator(), Credentials.fromEnv(&env).?, uri, .{ .converse_stream = "{\"text\":\"你好\"}" }, 1_709_168_523);
    try t.expectEqualStrings("AWS4-HMAC-SHA256 Credential=test-id/20240229/eu-west-2/bedrock/aws4_request, " ++
        "SignedHeaders=content-type;host;x-amz-date;x-amz-security-token, " ++
        "Signature=260bef85065853c2dc3f18863454078da75ca893d945e49c147224c552419d81", signed.authorization);
    try t.expectEqual(3, signed.headers.len);
    try t.expectEqualStrings("20240229T010203Z", signed.headers[1].value);
    try t.expectEqualStrings("x-amz-security-token", signed.headers[2].name);
    try t.expectEqualStrings("test/token+2024==", signed.headers[2].value);
}

test "Bedrock sign rejects unsigned query parameters and malformed header values" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const url = "https://example.test/model/test/converse-stream";
    var creds: Credentials = .{ .access_key_id = "test-id", .secret_access_key = "test-secret-only" };
    try t.expectError(error.InvalidBedrockUri, sign(arena.allocator(), t.io, creds, try std.Uri.parse(url ++ "?x=1"), "{}"));
    creds.session_token = "invalid\r\ntoken";
    try t.expectError(error.InvalidBedrockCredentials, sign(arena.allocator(), t.io, creds, try std.Uri.parse(url), "{}"));
}

test "Bedrock ListFoundationModels signs an empty GET on the control plane" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const url = try catalogUrl(a, try endpoint(a, null));
    try t.expectEqualStrings("https://bedrock.us-east-1.amazonaws.com/foundation-models", url);
    const creds: Credentials = .{ .access_key_id = "test-id", .secret_access_key = "test-secret-only" };
    const signed = try signAt(a, creds, try std.Uri.parse(url), .list_foundation_models, 1_440_938_160);
    try t.expectEqualStrings("AWS4-HMAC-SHA256 Credential=test-id/20150830/us-east-1/bedrock/aws4_request, " ++
        "SignedHeaders=host;x-amz-date, " ++
        "Signature=dac9b620244cddce66027fed74603dcd45b22fc5e1b76a50bd40428acc138426", signed.authorization);
    try t.expectEqual(2, signed.headers.len);
    try t.expectEqualStrings("application/json", signed.headers[0].value);
}

test "Bedrock catalog credentials match only the active regional or explicit runtime base" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = Env.init(t.allocator);
    defer env.deinit();
    try env.put("AWS_ACCESS_KEY_ID", "test-id");
    try env.put("AWS_SECRET_ACCESS_KEY", "test-secret-only");
    try env.put("AWS_REGION", "eu-central-1");
    const regional = "https://bedrock-runtime.eu-central-1.amazonaws.com";
    try t.expect(try Credentials.forCatalog(a, &env, regional) != null);
    try t.expectEqualStrings("https://bedrock.eu-central-1.amazonaws.com/foundation-models", try catalogUrl(a, regional));
    try t.expectEqualStrings("https://bedrock-fips.us-gov-west-1.amazonaws.com/foundation-models", try catalogUrl(a, "https://bedrock-runtime-fips.us-gov-west-1.amazonaws.com"));
    try t.expectEqualStrings("https://bedrock.cn-north-1.amazonaws.com.cn/foundation-models", try catalogUrl(a, "https://bedrock-runtime.cn-north-1.amazonaws.com.cn"));
    try t.expectEqualStrings(regional ++ ".example.org/foundation-models", try catalogUrl(a, regional ++ ".example.org"));
    try t.expect(try Credentials.forCatalog(a, &env, regional ++ ".example.org") == null);
    try t.expect(try Credentials.forCatalog(a, &env, try endpoint(a, null)) == null);
    const gateway = "http://127.0.0.1:8088/bedrock";
    try env.put("AWS_ENDPOINT_URL_BEDROCK_RUNTIME", gateway ++ "/");
    try t.expect(try Credentials.forCatalog(a, &env, gateway) != null);
    try t.expect(try Credentials.forCatalog(a, &env, gateway ++ "/draft") == null);
    try t.expect(try Credentials.forCatalog(a, &env, regional) == null);
    try t.expectEqualStrings(gateway ++ "/foundation-models", try catalogUrl(a, gateway));
}

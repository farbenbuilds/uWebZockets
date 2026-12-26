//! Optional worker-local access to S3-compatible object storage.

pub const Credentials = @import("credentials.zig").Credentials;
pub const signing = @import("signing.zig");
pub const xml = @import("xml.zig");

pub const Endpoint = @import("endpoint.zig").Endpoint;
pub const validate_endpoint = @import("endpoint.zig").validate_endpoint;
pub const Operation = @import("policy.zig").Operation;
pub const Failure = @import("policy.zig").Failure;
pub const RetryPolicy = @import("policy.zig").RetryPolicy;

pub const Config = @import("config.zig").Config;
pub const validate_config = @import("config.zig").validate_config;

const request = @import("request.zig");
pub const Object = request.Object;
pub const Destination = request.Destination;
pub const Get = request.Get;
pub const Body = request.Body;
pub const Put = request.Put;
pub const Copy = request.Copy;
pub const List = request.List;
pub const Upload = request.Upload;
pub const UploadPart = request.UploadPart;
pub const Complete = request.Complete;
pub const Request = request.Request;
pub const Presign = request.Presign;
pub const presign = request.presign;

const response = @import("response.zig");
pub const Metadata = response.Metadata;
pub const Outcome = response.Outcome;
pub const Result = response.Result;

const service = @import("service.zig");
pub const S3 = service.S3;
pub const StartError = service.StartError;
pub const Callback = service.Callback;
pub const Completion = service.Completion;
pub const hooks = service.hooks;
pub const submit = service.submit;
pub const cancel = service.cancel;

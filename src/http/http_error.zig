const std = @import("std");

pub const HttpError = error{
    BadRequest,
    Unauthorized,
    PaymentRequired,
    Forbidden,
    NotFound,
    MethodNotAllowed,
    NotAcceptable,
    ProxyAuthenticationRequired,
    RequestTimeout,
    Conflict,
    Gone,
    LengthRequired,
    PreconditionFailed,
    PayloadTooLarge,
    UriTooLong,
    UnsupportedMediaType,
    RangeNotSatisfiable,
    ExpectationFailed,
    MisdirectedRequest,
    UnprocessableContent,
    Locked,
    FailedDependency,
    TooEarly,
    UpgradeRequired,
    PreconditionRequired,
    TooManyRequests,
    RequestHeaderFieldsTooLarge,
    UnavailableForLegalReasons,
    InternalServerError,
    NotImplemented,
    BadGateway,
    ServiceUnavailable,
    GatewayTimeout,
    HttpVersionNotSupported,
    VariantAlsoNegotiates,
    InsufficientStorage,
    LoopDetected,
    NotExtended,
    NetworkAuthenticationRequired,
};

pub fn statusOf(err: HttpError) std.http.Status {
    return switch (err) {
        HttpError.BadRequest => .bad_request,
        HttpError.Unauthorized => .unauthorized,
        HttpError.PaymentRequired => .payment_required,
        HttpError.Forbidden => .forbidden,
        HttpError.NotFound => .not_found,
        HttpError.MethodNotAllowed => .method_not_allowed,
        HttpError.NotAcceptable => .not_acceptable,
        HttpError.ProxyAuthenticationRequired => .proxy_auth_required,
        HttpError.RequestTimeout => .request_timeout,
        HttpError.Conflict => .conflict,
        HttpError.Gone => .gone,
        HttpError.LengthRequired => .length_required,
        HttpError.PreconditionFailed => .precondition_failed,
        HttpError.PayloadTooLarge => .payload_too_large,
        HttpError.UriTooLong => .uri_too_long,
        HttpError.UnsupportedMediaType => .unsupported_media_type,
        HttpError.RangeNotSatisfiable => .range_not_satisfiable,
        HttpError.ExpectationFailed => .expectation_failed,
        HttpError.MisdirectedRequest => .misdirected_request,
        HttpError.UnprocessableContent => .unprocessable_entity,
        HttpError.Locked => .locked,
        HttpError.FailedDependency => .failed_dependency,
        HttpError.TooEarly => .too_early,
        HttpError.UpgradeRequired => .upgrade_required,
        HttpError.PreconditionRequired => .precondition_required,
        HttpError.TooManyRequests => .too_many_requests,
        HttpError.RequestHeaderFieldsTooLarge => .request_header_fields_too_large,
        HttpError.UnavailableForLegalReasons => .unavailable_for_legal_reasons,
        HttpError.InternalServerError => .internal_server_error,
        HttpError.NotImplemented => .not_implemented,
        HttpError.BadGateway => .bad_gateway,
        HttpError.ServiceUnavailable => .service_unavailable,
        HttpError.GatewayTimeout => .gateway_timeout,
        HttpError.HttpVersionNotSupported => .http_version_not_supported,
        HttpError.VariantAlsoNegotiates => .variant_also_negotiates,
        HttpError.InsufficientStorage => .insufficient_storage,
        HttpError.LoopDetected => .loop_detected,
        HttpError.NotExtended => .not_extended,
        HttpError.NetworkAuthenticationRequired => .network_authentication_required,
    };
}

pub fn toHttpError(err: anyerror, default_err: HttpError) HttpError {
    // Compares error values, not names: unrolled at comptime over HttpError.
    inline for (@typeInfo(HttpError).error_set.error_names.?) |name| {
        if (err == @field(anyerror, name)) {
            return @field(HttpError, name);
        }
    }
    return default_err;
}

test "every HttpError maps to a distinct 4xx or 5xx code with a reason phrase" {
    var seen: std.StaticBitSet(600) = .empty;
    inline for (@typeInfo(HttpError).error_set.error_names.?) |name| {
        const status = statusOf(@field(HttpError, name));
        const code = @backingInt(status);
        try std.testing.expect(code >= 400 and code < 600);
        try std.testing.expect(!seen.isSet(code));
        seen.set(code);
        try std.testing.expect(status.phrase() != null);
    }
}

test "toHttpError maps matching errors and falls back otherwise" {
    try std.testing.expectEqual(HttpError.TooManyRequests, toHttpError(error.TooManyRequests, HttpError.InternalServerError));
    try std.testing.expectEqual(HttpError.InternalServerError, toHttpError(error.OutOfMemory, HttpError.InternalServerError));
}

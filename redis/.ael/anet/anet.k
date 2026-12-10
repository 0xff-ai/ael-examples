import ael
import ael.impl
import ael.ref
import ext

ael.Interface("anet_socket_api") {
    mechanism = "api"
    compatibility = "internal POSIX C API linked into redis-server, redis-cli, and redis-benchmark"
    title = "POSIX socket helper API"
    statement = "Exposes non-blocking TCP/Unix socket setup, accept, connect, pipe, hostname resolution, and descriptor flag controls with caller-supplied error buffers."
}

ext.RedisOp(ref.component("anet"), "create_pipe") {
    interface = ref.interface("anet_socket_api")
    exec_context = "main_thread"
    title = "Create leak-free configured POSIX pipe"
    statement = "Creates a pipe(2) pair and applies caller-specified O_CLOEXEC/O_NONBLOCK flags to both ends, closing both fds if any fcntl call fails."
    effects = ["io"]
    post = ["On 0 return, fds[0] and fds[1] carry requested flags; on -1 return, neither descriptor is leaked."]
    errors = {
        PipeInitError = "Returns -1 after closing both ends if pipe(2) or fcntl(2) fails."
    }
}

ext.RedisOp(ref.component("anet"), "set_cloexec") {
    interface = ref.interface("anet_socket_api")
    exec_context = "main_thread"
    title = "Set FD_CLOEXEC with EINTR retry"
    statement = "Enables FD_CLOEXEC on a descriptor via fcntl(F_GETFD/F_SETFD), retrying on EINTR so forked and exec'd children never inherit kernel multiplexer or socket descriptors."
    effects = ["io"]
    post = ["FD_CLOEXEC is enabled on fd, or -1 is returned with errno preserved."]
}

ael.Decision("caller_owned_error_buffer") {
    title = "Caller-owned fixed error buffer instead of global errno strings"
    statement = "anet functions write formatted error messages into a caller-provided char err[ANET_ERR_LEN] buffer (or ignore when NULL) instead of returning heap strings or mutating global state."
    rationale = "Keeps anet stateless, allocation-free on error paths, and safe to reuse identically in redis-server, redis-cli, and redis-benchmark."
    motivated_by = [ref.requirement("reusable_networking_and_event_core")]
    governs = [ref.component("anet"), ref.interface("anet_socket_api")]
    rejected_alternatives = {
        sds_error_returns = "Using sds or serverLog would couple anet to Redis server internals and allocate on failure paths."
    }
}

impl.Bind(ref.interface("anet_socket_api")) {
    code = [impl.file("src/anet.h")]
    verified_by = [impl.file("tests/unit/networking.tcl", purpose = "Exercises TCP bind, port reconfiguration, source-address binding, and listener setup via anet.")]
}

impl.Bind(ref.component("anet").operation("create_pipe")) {
    code = [impl.symbol("anetPipe", file = "src/anet.c")]
}

impl.Bind(ref.component("anet").operation("set_cloexec")) {
    code = [impl.symbol("anetCloexec", file = "src/anet.c")]
}

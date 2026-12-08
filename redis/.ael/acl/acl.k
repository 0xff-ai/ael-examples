import ael
import ael.impl
import ael.ref
import ext

ael.Component("acl") {
    title = "ACL security"
    runtime = "main_loop"
    statement = "Owns ACL users, SHA-256 password authentication, per-user command/key/channel permissions, ACL LOG, and aclfile persistence."
    description = "Command permissions use a stable cmd->id bitmap (preserved across module reloads) plus allowed first-argument lists; clients with user == NULL (master link, AOF loader) bypass ACL checks."
    uses = [
        ael.Use(ref.component("libs")) { purpose = "rax user registry, sds patterns, sha256 password hashes." }
        ael.Use(ref.component("networking")) { purpose = "Disconnects clients whose user is deleted/disabled or loses pubsub channel access." }
        ael.Use(ref.component("module_api")) { purpose = "moduleNotifyUserChanged on re-authentication." }
    ]
    satisfies = [ref.requirement("access_control")]
    preserves = [ref.invariant("acl_checked_before_execution")]
}

impl.Bind(ref.component("acl")) {
    owns = [impl.glob("src/acl.c", purpose = "ACL user registry, SHA-256 authentication, permission bitmaps, ACL LOG, and aclfile load/save.")]
}

# --- State -----------------------------------------------------------------

ext.RedisState(ref.component("acl"), "users") {
    title = "ACL user registry"
    form = "store"
    persistence = "memory"
    access = "owner_only"
    concurrency = "single_owner"
    durability_stage = "volatile"
    owner_executor = "main_loop"
    statement = "Users rax (username -> user) containing the always-present 'default' user plus the bounded ACL LOG ring."
    preserves = [ref.invariant("acl_checked_before_execution")]
}

# --- Operations ------------------------------------------------------------

ext.RedisOp(ref.component("acl"), "check_permissions") {
    title = "ACL permission check"
    executor = "main_loop"
    statement = "Evaluates whether a client's effective user may execute a command with given argv across command bits, key patterns, and pubsub channels."
    reads = [ref.component("acl").state("users")]
    pre = ["cmd is resolved and argv matches arity; key positions come from command key specs or getkeys proc."]
    post = ["Returns ACL_OK, ACL_DENIED_CMD, ACL_DENIED_KEY, or ACL_DENIED_CHANNEL with the offending argv index."]
    effects = { forbids = ["io", "blocking"] }
    preserves = [ref.invariant("acl_checked_before_execution")]
}

impl.Bind(ref.component("acl").operation("check_permissions")) {
    code = [
        impl.symbol("ACLCheckAllPerm", file = "src/acl.c", purpose = "Top-level command, key-pattern, and pubsub channel authorization gate.")
        impl.symbol("ACLCheckAllUserCommandPerm", file = "src/acl.c", purpose = "Evaluates command bitmap and subcommand/first-arg rules for a user.")
        impl.symbol("ACLCheckCommandPerm", file = "src/acl.c", purpose = "Checks a single command against the user's cmd->id bitmap and selectors.")
        impl.symbol("ACLCheckKey", file = "src/acl.c", purpose = "Matches a key and read/write flags against the user's key patterns.")
    ]
    verified_by = [impl.file("tests/unit/acl.tcl"), impl.file("tests/unit/moduleapi/aclcheck.tcl")]
}

ext.RedisOp(ref.component("acl"), "authenticate") {
    title = "User credential authentication"
    executor = "main_loop"
    statement = "Verifies AUTH/HELLO credentials against SHA-256 password hashes in constant time and binds the client to the authenticated user."
    reads = [ref.component("acl").state("users")]
    pre = ["AUTH or HELLO AUTH supplies username (defaulting to 'default') and password."]
    post = ["On success c->user points to the target user and c->authenticated=1."]
    errors = {
        WRONGPASS = "Unknown user, disabled user, or no matching password hash (nopass users always succeed)."
    }
    preserves = [ref.invariant("acl_checked_before_execution")]
}

impl.Bind(ref.component("acl").operation("authenticate")) {
    code = [
        impl.symbol("ACLAuthenticateUser", file = "src/acl.c", purpose = "Binds client to authenticated user and records auth-reason failures in ACL LOG.")
        impl.symbol("ACLCheckUserCredentials", file = "src/acl.c", purpose = "Hashes supplied password with SHA-256 and checks against user's password list.")
        impl.symbol("time_independent_strcmp", file = "src/acl.c", purpose = "Constant-time password hash comparison to prevent timing leaks.")
    ]
    verified_by = [impl.file("tests/unit/auth.tcl"), impl.file("tests/unit/acl.tcl")]
}

ext.RedisCommand(ref.component("acl"), "set_user") {
    title = "ACL SETUSER mutation"
    interface = ref.interface("resp_protocol")
    arity = -3
    flags = ["admin", "noscript", "loading", "stale", "no_prop_ok"]
    acl = ["@admin", "@slow", "@dangerous"]
    statement = "Applies ACL SETUSER rules atomically via a copy-and-swap user object and disconnects pubsub clients that lose channel access."
    writes = [ref.component("acl").state("users")]
    pre = ["Caller authorized for @admin ACL SETUSER."]
    post = ["User rules updated atomically and affected pubsub subscribers disconnected via ACLKillPubsubClientsIfNeeded()."]
    errors = {
        ERR = "Invalid rule syntax aborts on the temporary copy, leaving the active user completely unchanged."
    }
}

impl.Bind(ref.component("acl").operation("set_user")) {
    code = [
        impl.symbol("ACLSetUser", file = "src/acl.c", purpose = "Parses and applies one ACL rule token to a user copy.")
        impl.symbol("aclCommand", file = "src/acl.c", purpose = "Dispatches ACL subcommands and swaps temporary user copies on SETUSER.")
        impl.symbol("ACLKillPubsubClientsIfNeeded", file = "src/acl.c", purpose = "Disconnects subscribed clients whose user lost pubsub channel access.")
    ]
    verified_by = [impl.file("tests/unit/acl.tcl")]
}

ext.RedisOp(ref.component("acl"), "load_file") {
    title = "ACL file load and save"
    executor = "main_loop"
    statement = "Loads aclfile into a fresh user registry and swaps it in only if every line parses cleanly, preserving the default user object identity."
    writes = [ref.component("acl").state("users")]
    pre = ["aclfile config directive is set to a readable path (or writable path for ACL SAVE)."]
    post = ["All users swapped atomically; the existing 'default' user struct is updated in place so live client pointers stay valid."]
    errors = {
        ERR = "Any parse or I/O error aborts the load with zero changes to active ACL rules."
    }
    effects = { has = ["io"] }
}

impl.Bind(ref.component("acl").operation("load_file")) {
    code = [
        impl.symbol("ACLLoadFromFile", file = "src/acl.c", purpose = "Parses aclfile into a staging rax and atomically replaces active users while preserving the default user pointer.")
        impl.symbol("ACLSaveToFile", file = "src/acl.c", purpose = "Persists users on demand via temp file and rename without fsync (CONFIG REWRITE persists inline redis.conf user directives).")
    ]
    verified_by = [impl.file("tests/unit/acl.tcl")]
}

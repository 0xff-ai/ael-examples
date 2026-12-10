import ael
import ael.impl
import ael.ref
import ext

ael.Component("acl") {
    runtime = "in_process_c_module"
    title = "Access Control Lists and authentication (acl)"
    statement = "Manages ACL users, SHA256 password hashes, command/category bitmasks, allowed first-arguments, key and Pub/Sub channel pattern rules, atomic ACL file loading/saving, and security audit logging."
    satisfies = [ref.requirement("role_based_acl_access_control")]
    preserves = [
        ref.invariant("acl_enforced_before_command_execution")
        ref.invariant("constant_time_password_verification")
        ref.invariant("acl_staged_user_mutation_and_pubsub_revocation")
        ref.invariant("acl_atomic_file_load_and_save")
        ref.invariant("acl_default_user_indestructible")
    ]
    uses = [
        ael.Use(ref.component("server")) {
            purpose = "Integrates user authentication state on client structs, command table ACL categories, and ACL commands via server.h."
        }
        ael.Use(ref.component("platform")) {
            purpose = "Hashes and compares user passwords using SHA256 primitives via sha256.h."
        }
    ]
    forbids = [
        ael.Forbid(ref.component("bio")) {
            reason = "ACL authentication and authorization evaluate synchronously in memory without BIO threads."
        }
        ael.Forbid(ref.component("aof")) {
            reason = "ACL state is managed via aclfile/config rather than direct AOF stream coupling."
        }
        ael.Forbid(ref.component("sentinel")) {
            reason = "Core ACL engine stays independent of Sentinel failover logic."
        }
        ael.Forbid(ref.component("cli_tools")) {
            reason = "ACL engine never depends on standalone CLI binaries."
        }
        ael.Forbid(ref.component("dev_utils")) {
            reason = "ACL engine never depends on offline utilities."
        }
        ael.Forbid(ref.component("example_modules")) {
            reason = "ACL engine never depends on external sample modules."
        }
    ]
}

ext.RedisConfig(ref.component("acl"), "aclfile") {
    config_name = "aclfile"
    mutable_flags = "protected"
    security_note = "Immutable at runtime (IMMUTABLE_CONFIG) and mutually exclusive with inline redis.conf user directives at startup so authorization policy cannot split across two sources or be repointed dynamically."
    set_at = "boot"
    default = ""
    title = "External ACL definitions file path (aclfile)"
    statement = "Path to the external ACL file loaded at startup and targeted by ACL LOAD and ACL SAVE; aborts startup if combined with inline redis.conf user entries."
}

ext.RedisConfig(ref.component("acl"), "acl_pubsub_default") {
    config_name = "acl-pubsub-default"
    mutable_flags = "protected"
    security_note = "Setting acl-pubsub-default to allchannels grants newly created ACL users unrestricted Pub/Sub channel access unless explicitly restricted with resetchannels."
    set_at = "dynamic"
    values = ["allchannels", "resetchannels"]
    default = "allchannels"
    title = "Default Pub/Sub channel policy for new ACL users (acl-pubsub-default)"
    statement = "Controls whether newly created users start with USER_FLAG_ALLCHANNELS or empty channel permissions."
}

ext.RedisConfig(ref.component("acl"), "acllog_max_len") {
    config_name = "acllog-max-len"
    mutable_flags = "dynamic"
    set_at = "dynamic"
    default = "128"
    title = "Maximum ACL security audit log entries (acllog-max-len)"
    statement = "Caps the in-memory ACLLog ring recording authentication failures and command/key/channel permission denials."
}

ael.Invariant("constant_time_password_verification") {
    category = "security"
    title = "Password hashes are verified in constant time and credentials are redacted"
    statement = "ACLCheckUserCredentials hashes candidate passwords with SHA256 and compares fixed-length hex digests via time_independent_strcmp (512-byte zero-padded branchless XOR loop); authCommand and ACL SETUSER redact credential arguments before slowlog or MONITOR recording."
    scope = [ref.component("acl")]
}

ael.Invariant("acl_staged_user_mutation_and_pubsub_revocation") {
    category = "security"
    title = "ACL SETUSER validates atomically on a staging copy and revokes disallowed Pub/Sub sessions"
    statement = "aclCommand applies all ACL SETUSER modifiers to an unlinked temporary user struct and discards it on any invalid rule without mutating live users; when channel permissions shrink, ACLKillPubsubClientsIfNeeded disconnects subscribed clients violating the new allowlist."
    scope = [ref.component("acl")]
}

ael.Invariant("acl_atomic_file_load_and_save") {
    category = "security"
    title = "ACL LOAD swaps atomically with rollback and ACL SAVE publishes via temp rename"
    statement = "ACLLoadFromFile builds a fresh Users radix tree and rolls back completely to old_users on any syntax, duplicate-user, or modifier error; ACLSaveToFile writes to a temp file and atomically rename(2)s over aclfile; startup exits if both aclfile and inline redis.conf users are present."
    scope = [ref.component("acl")]
    assumes = [ref.assumption("posix_rename_atomic_same_fs")]
}

ael.Invariant("acl_default_user_indestructible") {
    category = "security"
    title = "The default user cannot be deleted and its pointer stays stable across reloads"
    statement = "ACL DELUSER rejects removing 'default', and ACLLoadFromFile copies the reloaded (or recreated) default user's rules into the pinned DefaultUser struct in place so existing client pointers never dangle."
    scope = [ref.component("acl")]
}

ext.RedisState(ref.component("acl"), "acl_users_table") {
    memory_accounting = "zmalloc_tracked"
    cow_impact = "low"
    form = "store"
    persistence = "memory"
    access = "owner_only"
    concurrency = "single_owner"
    phases = ["default_only", "configured", "reloading"]
    transitions = [
        ael.Transition {
            from = "default_only"
            to = "configured"
            via = [ref.component("acl").operation("mutate_acl_user"), ref.component("acl").operation("load_acl_file")]
            condition = "users added via ACL SETUSER, redis.conf, or aclfile"
        }
        ael.Transition {
            from = "configured"
            to = "reloading"
            via = [ref.component("acl").operation("load_acl_file")]
            condition = "ACLLoadFromFile allocated fresh Users radix tree while retaining old_users for rollback"
        }
        ael.Transition {
            from = "reloading"
            to = "configured"
            via = [ref.component("acl").operation("load_acl_file")]
            condition = "reload committed (DefaultUser updated in place) or rolled back cleanly to old_users"
        }
    ]
    title = "Active ACL users radix tree (Users, DefaultUser)"
    statement = "In-memory radix tree mapping usernames to user permission structs (password hashes, command bitmaps, allowed_firstargs, key patterns, and Pub/Sub channel patterns) with pinned DefaultUser."
    preserves = [ref.invariant("acl_default_user_indestructible"), ref.invariant("acl_atomic_file_load_and_save")]
}

ext.RedisState(ref.component("acl"), "acl_audit_log") {
    memory_accounting = "zmalloc_tracked"
    cow_impact = "low"
    form = "log"
    persistence = "memory"
    access = "owner_only"
    concurrency = "single_owner"
    phases = ["empty", "recording", "capped"]
    transitions = [
        ael.Transition {
            from = "empty"
            to = "recording"
            via = [ref.component("acl").operation("authenticate_user"), ref.component("acl").operation("check_permissions")]
            condition = "failed AUTH or NOPERM denial pushed entry onto ACLLog"
        }
        ael.Transition {
            from = "recording"
            to = "capped"
            via = [ref.component("acl").operation("authenticate_user"), ref.component("acl").operation("check_permissions")]
            condition = "ACLLog length reached server.acllog_max_len; oldest entries evicted FIFO"
        }
        ael.Transition {
            from = "recording"
            to = "empty"
            via = [ref.component("acl").operation("mutate_acl_user")]
            condition = "ACL LOG RESET cleared all audit entries"
        }
        ael.Transition {
            from = "capped"
            to = "empty"
            via = [ref.component("acl").operation("mutate_acl_user")]
            condition = "ACL LOG RESET cleared all audit entries"
        }
    ]
    title = "Bounded ACL security audit log (ACLLog)"
    statement = "Bounded list recording failed authentications and command/key/channel authorization denials with context, username, and client metadata."
    preserves = [ref.invariant("acl_enforced_before_command_execution")]
}

ext.RedisOp(ref.component("acl"), "authenticate_user") {
    exec_context = "main_thread"
    title = "Verify user credentials in constant time and bind client user"
    statement = "Looks up username in Users, rejects missing or USER_FLAG_DISABLED users, accepts USER_FLAG_NOPASS or matches SHA256-hashed passwords via time_independent_strcmp, updates c->authenticated/c->user, notifies modules, and logs ACL_DENIED_AUTH on failure."
    reads = [ref.component("acl").state("acl_users_table")]
    writes = [ref.component("acl").state("acl_audit_log")]
    effects = { has = ["allocates"], forbids = ["blocking", "io"] }
    errors = {
        ENOENT = "Username does not exist; logs ACL_DENIED_AUTH without altering client auth state."
        EINVAL = "User is disabled or no SHA256 password hash matched; logs ACL_DENIED_AUTH."
    }
    preserves = [ref.invariant("constant_time_password_verification"), ref.invariant("acl_enforced_before_command_execution")]
}

ext.RedisOp(ref.component("acl"), "check_permissions") {
    exec_context = "main_thread"
    title = "Evaluate command, first-arg, key-pattern, and Pub/Sub ACL permissions"
    statement = "Enforces command bitmap + allowed_firstargs (bypassed only for CMD_NO_AUTH or USER_FLAG_ALLCOMMANDS), matches extracted command keys against glob patterns (~pattern) unless USER_FLAG_ALLKEYS or CMD_PUBSUB, and checks PUBLISH/SUBSCRIBE/PSUBSCRIBE channels against &patterns (literal match for PSUBSCRIBE)."
    reads = [ref.component("acl").state("acl_users_table")]
    writes = [ref.component("acl").state("acl_audit_log")]
    effects = { forbids = ["blocking", "io"] }
    errors = {
        ACL_DENIED_CMD = "Command bit unset and no allowed_firstargs subcommand match."
        ACL_DENIED_KEY = "At least one extracted key argument failed all user key glob patterns."
        ACL_DENIED_CHANNEL = "Pub/Sub channel or pattern argument failed user channel allowlist."
    }
    preserves = [ref.invariant("acl_enforced_before_command_execution")]
}

ext.RedisOp(ref.component("acl"), "mutate_acl_user") {
    exec_context = "main_thread"
    title = "Stage and commit ACL SETUSER/DELUSER mutations and default-user password updates"
    statement = "Redacts all ACL SETUSER arguments before staging rules onto an unlinked temporary user, rejects invalid modifiers atomically, disconnects Pub/Sub clients whose active channels were revoked, blocks deleting 'default', and disconnects clients of deleted users."
    reads = [ref.component("acl").state("acl_users_table")]
    writes = [ref.component("acl").state("acl_users_table"), ref.component("acl").state("acl_audit_log")]
    effects = { has = ["allocates"], forbids = ["blocking", "io"] }
    errors = {
        InvalidModifier = "Frees temporary staging user and returns error without modifying existing user rules."
        DefaultUserProtected = "ACL DELUSER refuses deleting 'default' and returns error."
    }
    preserves = [
        ref.invariant("acl_staged_user_mutation_and_pubsub_revocation")
        ref.invariant("acl_default_user_indestructible")
        ref.invariant("constant_time_password_verification")
    ]
}

ext.RedisOp(ref.component("acl"), "load_acl_file") {
    exec_context = "main_thread"
    title = "Atomically reload ACL rules from aclfile or startup config"
    statement = "Parses all user lines into a fresh Users radix tree, rejects malformed lines, duplicate users, or invalid modifiers by rolling back cleanly to old_users, and on success copies the new default user into the pinned DefaultUser struct in place."
    reads = [ref.component("acl").state("acl_users_table")]
    writes = [ref.component("acl").state("acl_users_table")]
    effects = ["io", "blocking", "allocates"]
    errors = {
        LoadErrors = "Frees temporary Users tree, restores old_users intact, and returns accumulated line-numbered error string (aborting boot at startup)."
    }
    preserves = [ref.invariant("acl_atomic_file_load_and_save"), ref.invariant("acl_default_user_indestructible")]
}

ext.RedisOp(ref.component("acl"), "save_acl_file") {
    exec_context = "main_thread"
    durability_stage = "atomic_rename"
    commits = "Serializes all active Users entries to '<aclfile>.tmp-<pid>-<ms>', writes full SDS payload, closes fd, and atomically rename(2)s over server.acl_filename."
    rollback_on_error = "Closes fd and unlinks the temp file on open, short write, or rename failure, leaving the previous aclfile untouched."
    title = "Persist active ACL users atomically to aclfile"
    statement = "Serializes the in-memory Users radix tree to a temporary file and atomically replaces server.acl_filename via rename(2)."
    reads = [ref.component("acl").state("acl_users_table")]
    effects = ["io", "blocking", "allocates"]
    pre = ["server.acl_filename is non-empty."]
    errors = {
        C_ERR = "Open, write, or rename failed; temp file unlinked and prior aclfile preserved."
    }
    preserves = [ref.invariant("acl_atomic_file_load_and_save")]
}

ael.Flow("acl_auth_and_enforcement_flow") {
    mode = "pipeline"
    trigger = ref.component("acl").operation("authenticate_user")
    title = "Authentication and per-command ACL enforcement pipeline"
    statement = "Clients authenticate via constant-time SHA256 verification and then pass command, first-arg, key-pattern, and Pub/Sub channel authorization checks on every protected command."
    steps = [
        ael.Step(ref.component("acl").operation("authenticate_user")) {
            action = "Verify credentials via SHA256 and time_independent_strcmp and attach user struct to client."
        }
        ael.Step(ref.component("acl").operation("check_permissions")) {
            action = "Validate command bitmask/first-arg, key glob patterns, and Pub/Sub channel rules before execution."
        }
    ]
    preserves = [
        ref.invariant("constant_time_password_verification")
        ref.invariant("acl_enforced_before_command_execution")
    ]
}

ael.Decision("staged_user_and_tree_swap_updates") {
    title = "Stage ACL SETUSER and ACL LOAD mutations onto unlinked structures before committing"
    statement = "ACL SETUSER builds changes on an unlinked temporary user copy, and ACLLoadFromFile populates a brand-new Users radix tree before swapping (updating DefaultUser in place)."
    rationale = "Prevents syntax errors mid-command or mid-file from leaving a user half-configured with unintended permissions or dangling client pointers."
    motivated_by = [ref.requirement("role_based_acl_access_control")]
    governs = [ref.component("acl").operation("mutate_acl_user"), ref.component("acl").operation("load_acl_file")]
    rejected_alternatives = {
        in_place_rule_mutation = "Applying modifiers directly to live user structs leaves partial privilege escalations or lockouts whenever a later token fails."
    }
}

impl.Bind(ref.component("acl")) {
    owns = [impl.glob("src/acl.c")]
}

impl.Bind(ref.component("acl").operation("authenticate_user")) {
    code = [
        impl.symbol("ACLAuthenticateUser", file = "src/acl.c")
        impl.symbol("time_independent_strcmp", file = "src/acl.c")
    ]
    verified_by = [
        impl.file("tests/unit/auth.tcl", purpose = "Tests AUTH/requirepass verification, WRONGPASS errors, and pre-auth rejection.")
        impl.file("tests/unit/acl.tcl", purpose = "Tests multi-user SHA256 password authentication, disabled users, and ACL LOG auth entries.")
    ]
}

impl.Bind(ref.component("acl").operation("check_permissions")) {
    code = [impl.symbol("ACLCheckAllPerm", file = "src/acl.c")]
    verified_by = [
        impl.file("tests/unit/acl.tcl", purpose = "Tests command category bitmasks, allowed first-args, key patterns, and Pub/Sub channel authorization.")
    ]
}

impl.Bind(ref.component("acl").operation("mutate_acl_user")) {
    code = [
        impl.symbol("aclCommand", file = "src/acl.c")
        impl.symbol("ACLSetUser", file = "src/acl.c")
    ]
    verified_by = [
        impl.file("tests/unit/acl.tcl", purpose = "Tests atomic ACL SETUSER staging, default-user deletion guard, and Pub/Sub client disconnection on revocation.")
        impl.file("tests/unit/introspection.tcl", purpose = "Verifies MONITOR/slowlog redaction of ACL SETUSER and AUTH credentials.")
    ]
}

impl.Bind(ref.component("acl").operation("load_acl_file")) {
    code = [impl.symbol("ACLLoadFromFile", file = "src/acl.c")]
    verified_by = [
        impl.file("tests/unit/acl.tcl", purpose = "Tests atomic ACL LOAD rollback on invalid file lines and DefaultUser pointer stability.")
    ]
}

impl.Bind(ref.component("acl").operation("save_acl_file")) {
    code = [impl.symbol("ACLSaveToFile", file = "src/acl.c")]
    verified_by = [
        impl.file("tests/unit/acl.tcl", purpose = "Tests ACL SAVE serialization, atomic file replacement, and reload round-trips.")
    ]
}

impl.Bind(ref.invariant("constant_time_password_verification")) {
    verified_by = [
        impl.file("tests/unit/auth.tcl", purpose = "Exercises password authentication and credential handling.")
        impl.file("tests/unit/acl.tcl", purpose = "Tests SHA256 password hashes and ACL SETUSER/AUTH redaction.")
    ]
}

impl.Bind(ref.invariant("acl_staged_user_mutation_and_pubsub_revocation")) {
    verified_by = [impl.file("tests/unit/acl.tcl", purpose = "Verifies invalid ACL SETUSER leaves user unchanged and channel revocation disconnects Pub/Sub clients.")]
}

impl.Bind(ref.invariant("acl_atomic_file_load_and_save")) {
    verified_by = [impl.file("tests/unit/acl.tcl", purpose = "Verifies ACL LOAD all-or-nothing rollback, ACL SAVE round-trip, and aclfile vs redis.conf conflict rejection.")]
}

impl.Bind(ref.invariant("acl_default_user_indestructible")) {
    verified_by = [impl.file("tests/unit/acl.tcl", purpose = "Verifies ACL DELUSER default rejection and default user preservation across ACL LOAD.")]
}

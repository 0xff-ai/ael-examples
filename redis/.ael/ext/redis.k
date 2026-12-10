import ael

type ExecContext = "main_thread" | "fork_child" | "main_or_fork_child" | "bio_worker" | "io_worker" | "module_thread" | "signal_handler" | "offline_cli"
type DurabilityStage = "memory_buffer" | "page_cache" | "fsynced" | "atomic_rename"
type ChecksumKind = "crc64_le" | "crc16_ccitt" | "none" | "delegated"
type WireFraming = "resp" | "binary_fixed" | "line_delimited" | "tls_stream"
type ConfigMutability = "dynamic" | "immutable" | "protected" | "sensitive"
type MemoryAccounting = "zmalloc_tracked" | "evictable_keyspace" | "client_buffer" | "untracked_os"
type CowImpact = "low" | "high_write_amplification"

schema RedisOp[comp: ael.ComponentRef, slug: str](ael.Operation):
    """Redis operation extending ael.Operation with execution context, cross-executor handoff, locking, and crash-commit/rollback contracts."""
    id = "${comp.id}::${slug}" if (comp and len(slug) > 0) else ""
    component: ael.ComponentRef = comp
    subtype = "redis_op"
    exec_context: ExecContext
    handoff_from?: ExecContext
    handoff_to?: ExecContext
    handoff_channel?: str
    lock_discipline?: str
    durability_stage?: DurabilityStage
    commits?: str
    rollback_on_error?: str
    async_signal_safe?: bool
    cow_safe?: bool
    check:
        (async_signal_safe == True) if exec_context == "signal_handler", "signal_handler operations must declare async_signal_safe = True"
        (cow_safe == True) if exec_context == "fork_child", "fork_child operations must declare cow_safe = True"
        (handoff_channel and len(handoff_channel.strip()) > 0) if (handoff_from or handoff_to or exec_context == "io_worker"), "cross-executor handoff and io_worker operations must declare handoff_channel"
        (lock_discipline and len(lock_discipline.strip()) > 0) if exec_context == "module_thread", "module_thread operations must declare lock_discipline"
        (commits and len(commits.strip()) > 0) if durability_stage in ["fsynced", "atomic_rename"], "durable operations (fsynced/atomic_rename) must declare commits"
        (rollback_on_error and len(rollback_on_error.strip()) > 0) if durability_stage in ["fsynced", "atomic_rename"], "durable operations (fsynced/atomic_rename) must declare rollback_on_error"

schema DiskFormat[slug: str](ael.Interface):
    """Durable on-disk or replication-stream format extending ael.Interface with versioning and compatibility contracts."""
    id = slug
    mechanism = "format"
    subtype = "disk_format"
    format_version: str
    checksum: ChecksumKind
    forward_compat_rule: str
    check:
        len(format_version.strip()) > 0, "DiskFormat must declare a non-empty format_version"
        len(forward_compat_rule.strip()) > 0, "DiskFormat must declare a non-empty forward_compat_rule"

schema WireFormat[slug: str](ael.Interface):
    """Network or IPC wire protocol extending ael.Interface with framing, versioning, and auth-boundary contracts."""
    id = slug
    mechanism = "wire"
    subtype = "wire_format"
    protocol_version: str
    framing: WireFraming
    auth_boundary: str
    check:
        len(protocol_version.strip()) > 0, "WireFormat must declare a non-empty protocol_version"
        len(auth_boundary.strip()) > 0, "WireFormat must declare a non-empty auth_boundary"

schema RedisConfig[comp: ael.ComponentRef, slug: str](ael.Config):
    """Redis configuration directive extending ael.Config with exact redis.conf name and mutability/protection flags."""
    id = "${comp.id}::${slug}" if (comp and len(slug) > 0) else ""
    component: ael.ComponentRef = comp
    subtype = "redis_config"
    config_name: str
    mutable_flags: ConfigMutability
    security_note?: str
    check:
        len(config_name.strip()) > 0, "RedisConfig must declare a non-empty config_name"
        (security_note and len(security_note.strip()) > 0) if mutable_flags in ["protected", "sensitive"], "protected or sensitive RedisConfig directives must declare security_note"

schema RedisState[comp: ael.ComponentRef, slug: str](ael.State):
    """Redis stateful store extending ael.State with zmalloc/eviction memory accounting and fork copy-on-write impact."""
    id = "${comp.id}::${slug}" if (comp and len(slug) > 0) else ""
    component: ael.ComponentRef = comp
    subtype = "redis_state"
    memory_accounting: MemoryAccounting
    cow_impact?: CowImpact
    fork_isolation_note?: str
    check:
        (fork_isolation_note and len(fork_isolation_note.strip()) > 0) if cow_impact == "high_write_amplification", "high_write_amplification RedisState must declare fork_isolation_note"

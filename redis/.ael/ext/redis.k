"""Redis-specific AEL vocabulary: commit milestones, execution-context ops, durability-staged state, commands, configs, and wire/on-disk formats."""
import ael

schema RedisCommit:
    """One persistence, replication, or client-acknowledgment milestone in a Redis commit path."""
    kind: "append" | "write" | "fsync" | "rename" | "reply"
    durability: "volatile" | "page_cache" | "media" | "replica"
    # Recovery behavior when this stage fails or produces a short write.
    recovery?: str

    check:
        (recovery and len(recovery) > 0) if kind == "write", "write commit stage must declare short-write recovery"
        durability == "media" if kind == "fsync", "fsync commit stage must claim media durability"
        kind in ["fsync", "rename"] if durability == "media", "only fsync or rename commit stages may claim media durability"

schema RedisOp[comp: ael.ComponentRef, slug: str](ael.Operation):
    """A Redis runtime operation declaring its execution thread, cross-thread handoff, and ordered commit milestones."""
    id = "${comp.id}::${slug}" if (comp and len(slug) > 0) else ""
    component: ael.ComponentRef = comp
    subtype: str = "redis_op"
    executor: "main_loop" | "io_threads" | "bio" | "forked_child" = "main_loop"
    # Originating executor when work crosses a thread or process boundary.
    handoff_from?: "main_loop" | "io_threads" | "bio" | "forked_child"
    # Ordered persistence/reply milestones executed by this operation.
    commits?: [RedisCommit]

    check:
        all s in writes { not s.id.startswith("keyspace::") } if (executor == "io_threads" and writes), "io_threads executor must never write keyspace state"
        (handoff_from and len(handoff_from) > 0) if executor == "bio", "bio executor operations must declare handoff_from"
        len(pre or []) > 0 if (commits and any c in commits { c.durability == "media" }), "media-durable RedisOp must declare caller preconditions"

schema RedisState[comp: ael.ComponentRef, slug: str](ael.State):
    """A Redis state container declaring its durability stage and owning executor."""
    id = "${comp.id}::${slug}" if (comp and len(slug) > 0) else ""
    component: ael.ComponentRef = comp
    subtype: str = "redis_state"
    durability_stage: "volatile" | "page_cache" | "media" | "replicated" = "volatile"
    owner_executor: "main_loop" | "io_threads" | "bio" | "forked_child" = "main_loop"

    check:
        durability_stage != "media" if form == "cache", "cache state must not claim media durability"
        persistence != "memory" if durability_stage == "media", "media durability_stage requires non-memory persistence"

schema RedisCommand[comp: ael.ComponentRef, slug: str](ael.Operation):
    """A Redis command or command family dispatched on the main event loop."""
    id = "${comp.id}::${slug}" if (comp and len(slug) > 0) else ""
    component: ael.ComponentRef = comp
    subtype: str = "redis_command"
    arity: int
    flags: [str] = []
    acl: [str] = []
    propagates: bool = "write" in flags

    check:
        arity != 0, "Redis command arity must be non-zero"
        not ("write" in flags and "readonly" in flags), "command cannot be both write and readonly"
        not ("write" in flags and not propagates and "no_prop_ok" not in flags), "write command must propagate to AOF/replicas unless marked no_prop_ok"
        len(acl) > 0, "Redis command must declare at least one ACL category"

schema RedisConfig[comp: ael.ComponentRef, slug: str](ael.Config):
    """A redis.conf directive with runtime mutability validated against Config.set_at."""
    id = "${comp.id}::${slug}" if (comp and len(slug) > 0) else ""
    component: ael.ComponentRef = comp
    subtype: str = "redis_config"
    runtime_mutable: bool = True

    check:
        set_at == "dynamic" if runtime_mutable, "runtime_mutable config must declare set_at = \"dynamic\""
        set_at != "dynamic" if not runtime_mutable, "immutable config must not declare set_at = \"dynamic\""

schema WireFormat[slug: str](ael.Interface):
    """A Redis wire protocol or durable on-disk format with explicit magic/framing, version floor, and integrity checks."""
    id = slug
    subtype: str = "wire_format"
    min_version: str
    magic: str
    integrity: str

    check:
        mechanism in ["wire", "format"], "WireFormat mechanism must be wire or format"
        len(min_version) > 0, "WireFormat must declare min_version"
        len(magic) > 0, "WireFormat must declare magic or framing signature"
        len(integrity) > 0, "WireFormat must declare how corruption or framing errors are detected"

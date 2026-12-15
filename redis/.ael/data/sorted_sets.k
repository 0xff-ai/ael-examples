import ael
import ael.impl
import ael.ref

_types = ref.component("types")

ael.Invariant("sorted_set_indexes") {
    title = "Sorted set index agreement"
    category = "consistency"
    statement = "A stored sorted set gives each member one score and orders equal scores lexicographically by member bytes."
    description = "Rank, range and member lookup must agree across encoding changes, page splits, score updates and partial index rebuilds."
    scope = [_types.operation("update_sorted_set")]
}

impl.Bind(ref.invariant("sorted_set_indexes")) {
    verified_by = [impl.file("tests/unit/type/zset.tcl", purpose="Deletes the same range by rank and score, compares results and checks survivor ranks, missing members and subsequent updates.")]
    unverified = [impl.Gap {reason = "Comparing two paths through the same tree could miss a shared error in tie ordering across leaves."}]
}

ael.Operation(_types, "update_sorted_set") {
    title = "Maintain sorted set order"
    statement = "Sorted set mutations keep member lookup, ordered scans and rank counts consistent in listpack and B+ tree representations."
    description = "Large sets store member data in score leaves. The hash index points to leaves and uses short tags to reject candidates. Compare the full member on a tag match. Keep lookups valid while moving leaves between tables during resize."
    reads = [ref.component("keyspace").state("keys")]
    writes = [ref.component("keyspace").state("keys")]
    preserves = [ref.invariant("sorted_set_indexes")]
    satisfies = [ref.requirement("typed_storage")]
}

impl.Bind(_types.operation("update_sorted_set")) {
    code = [
        impl.symbol("zsetAdd")
        impl.symbol("zsetConvert")
        impl.symbol("zbtreeUpdateScore")
        impl.symbol("zbtreeDeleteRangeByRank")
        impl.symbol("zbtreeDeleteRangeByScore")
    ]
    verified_by = [impl.file("tests/unit/type/zset.tcl", purpose="Forces packed tree edge splits and checks forward and reverse ranges after deleting interior ranks.")]
    unverified = [impl.Gap {reason = "Correct range scans alone do not prove that the member hash index handles collisions during incremental resize."}]
}

ael.Decision("packed_score_tree") {
    title = "Pack ordered member data"
    statement = "Redis stores large sorted sets in a packed B+ tree with a compact auxiliary member index."
    rationale = "Score leaves own the member bytes and carry consecutive ranges. Leaf identifiers let the hash table share those records, while subtree counts support rank queries."
    governs = [_types.operation("update_sorted_set")]
    motivated_by = [ref.invariant("sorted_set_indexes")]
    rejected_alternatives = {stored_skiplist = "The general dictionary and skiplist require more per-member structure. Set algebra can still use a temporary skiplist."}
}

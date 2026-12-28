//! Intrusive lists, no machine-stack recursion.
const Node = extern struct { left: u32, right: u32, link: u32, mark: u32, field: u64, key: u64 };
fn push(nodes: [*]Node, n: u32, head: *u32, id: u32) void {
    if (id == n or nodes[id].mark != 0) return;
    nodes[id].mark = 1;
    nodes[id].link = head.*;
    head.* = id;
}
export fn objects(mode: u32, n: u32, nodes: [*]Node, requests: [*]const u32, out: [*]u32) u64 {
    var sum: u64 = 0;
    switch (mode) {
        0 => {
            var head = requests[0];
            for (0..n) |i| {
                const item = &nodes[head];
                out[i] = head;
                sum += head;
                item.mark = 0;
                item.field = i;
                head = item.link;
            }
        },
        1 => for (0..n) |i| {
            out[i] = @truncate(nodes[requests[i]].field);
            sum += out[i];
        },
        2 => for (0..n) |i| {
            const key = requests[i];
            var pos = (key *% 2654435761) & (n - 1);
            while (nodes[pos].key != 0 and nodes[pos].key != key) pos = (pos + 1) & (n - 1);
            out[i] = if (nodes[pos].key == 0) 0 else @truncate(nodes[pos].field);
            sum += out[i];
        },
        3 => {
            var head = n;
            push(nodes, n, &head, requests[0]);
            while (head != n) {
                const item = &nodes[head];
                head = item.link;
                push(nodes, n, &head, item.left);
                push(nodes, n, &head, item.right);
            }
            for (0..n) |i| {
                out[i] = nodes[i].mark;
                sum += out[i];
            }
        },
        else => unreachable,
    }
    return sum;
}

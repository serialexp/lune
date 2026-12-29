// A stand-in for gothab's release API, for tools/install-smoke.sh.
//
//   node|bun tools/fake-release-server.ts <root> <version>
//
// Serves the files under <root> on a free loopback port and prints
// "port <n>". `/` answers a release list as gothab writes it (compact JSON,
// newest first) and `/none` an empty one. Only <version> has files, so
// picking any other release fails the install. Runs under Node's type
// stripping, so only erasable TypeScript here.
import { readFile } from "node:fs/promises";
import { createServer } from "node:http";
import type { AddressInfo } from "node:net";
import { join, resolve, sep } from "node:path";

const [rootArg, version, mode] = process.argv.slice(2);
if (rootArg === undefined || version === undefined) {
    console.error("usage: tools/fake-release-server.ts <root> <version>");
    process.exit(2);
}
const root = resolve(rootArg);

const notes = 'quotes ,"tag_name":"v9.9.9","is_prerelease":false, in its notes';
function release(tag: string, kind: "full" | "draft" | "pre" = "full") {
    return {
        id: "0",
        tag_name: tag,
        name: `mahina ${tag}`,
        body: notes,
        is_draft: kind === "draft",
        is_prerelease: kind === "pre",
        target_sha: "0",
        assets: [{ id: "1", name: `mahina-${tag}-SHA256SUMS` }],
    };
}
const releases = mode === "--only" ? [release(version)] : [
    release("v0.9.3"),
    release("v1.0.0", "pre"),
    release("v2.0.0", "draft"),
    release("v1.0.0-rc.1"),
    release(version),
    release("v0.9.2"),
];

const server = createServer(async (req, res) => {
    const path = decodeURIComponent((req.url ?? "/").split("?")[0]);
    if (path === "/" || path === "/none") {
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end(JSON.stringify({ releases: path === "/" ? releases : [] }));
        return;
    }
    const file = join(root, path);
    try {
        if (!file.startsWith(root + sep)) throw new Error("outside the root");
        const body = await readFile(file);
        res.writeHead(200, { "Content-Type": "application/octet-stream" });
        res.end(body);
    } catch {
        res.writeHead(404);
        res.end();
    }
});
server.listen(0, "127.0.0.1", () => {
    console.log(`port ${(server.address() as AddressInfo).port}`);
});

import fs from "node:fs";
import path from "node:path";

const root = process.cwd();
const output = path.join(root, "dist");
const workerUrl = String(process.env.TE7_ROOM_WORKER_URL || "").trim().replace(/\/$/, "");

if (fs.existsSync(output)) fs.rmSync(output, { recursive: true, force: true });
fs.mkdirSync(output, { recursive: true });

for (const file of ["index.html", "runner-vs-hunter.html"]) {
  const source = fs.readFileSync(path.join(root, file), "utf8");
  const built = source.replaceAll("__TE7_ROOM_WORKER_URL__", workerUrl);
  fs.writeFileSync(path.join(output, file), built, "utf8");
}

console.log("Cloudflare Pages output built in dist/");
if (!workerUrl) {
  console.warn("TE7_ROOM_WORKER_URL is unset. Online movement will show a setup warning until this Pages build variable is configured.");
}

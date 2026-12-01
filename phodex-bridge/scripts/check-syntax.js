// FILE: check-syntax.js
// Purpose: Verifies JavaScript syntax across bridge directories without external dependencies.
// Layer: Build / CI script
// Exports: none (CLI entrypoint)

const fs = require("fs");
const path = require("path");
const { execFileSync } = require("child_process");

const TARGET_EXTENSIONS = new Set([".js", ".cjs", ".mjs"]);

function collectFiles(rootDir) {
  const results = [];
  if (!fs.existsSync(rootDir)) {
    return results;
  }

  for (const entry of fs.readdirSync(rootDir, { withFileTypes: true })) {
    if (entry.name === "node_modules" || entry.name === "fixtures" || entry.name.startsWith(".")) {
      continue;
    }
    const fullPath = path.join(rootDir, entry.name);
    if (entry.isDirectory()) {
      results.push(...collectFiles(fullPath));
    } else if (entry.isFile() && TARGET_EXTENSIONS.has(path.extname(entry.name))) {
      results.push(fullPath);
    }
  }
  return results;
}

const packageRoot = path.resolve(__dirname, "..");
const files = ["bin", "scripts", "src", "test"]
  .flatMap((dir) => collectFiles(path.join(packageRoot, dir)));

for (const file of files) {
  execFileSync(process.execPath, ["--check", file], { stdio: "inherit" });
}

console.log(`Syntax check passed for ${files.length} files.`);

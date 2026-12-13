import { build } from "esbuild"

await build({
  entryPoints: ["entry.js"],
  bundle: true,
  format: "esm",
  minify: true,
  target: "es2020",
  legalComments: "eof",
  outfile: "../../vendor/javascript/notes_editor.js"
})

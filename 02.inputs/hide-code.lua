-- Drops echoed source code and printed console output from a render, keeping figures, tables and prose.
-- Run from 01.manuscript: quarto render manuscript-2026-11-26.qmd --to docx --lua-filter ../02.inputs/hide-code.lua
function CodeBlock(el)
  if el.classes:includes("cell-code") then return {} end
end

function Div(el)
  if el.classes:includes("cell-output-stdout") or el.classes:includes("cell-output-stderr") then return {} end
end

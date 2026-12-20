// Scratch fake OpenAI-compatible chat server on 127.0.0.1 for a real pi run.
// Synthetic model: turn 1 answers with an edit written as text (XML tool_call
// markup, no real tool call); any later request answers plain prose.
import http from "node:http";
import { appendFileSync } from "node:fs";

const port = Number(process.env.PORT);
const log = process.env.REQLOG;
let n = 0;

function sse(res, text) {
  const chunk = (delta, finish) => ({
    id: "chatcmpl-fake", object: "chat.completion.chunk", created: 0, model: "fake-model",
    choices: [{ index: 0, delta, finish_reason: finish }],
  });
  res.write(`data: ${JSON.stringify(chunk({ role: "assistant", content: "" }, null))}\n\n`);
  res.write(`data: ${JSON.stringify(chunk({ content: text }, null))}\n\n`);
  res.write(`data: ${JSON.stringify(chunk({}, "stop"))}\n\n`);
  res.write("data: [DONE]\n\n");
  res.end();
}

http.createServer((req, res) => {
  let body = "";
  req.on("data", (d) => (body += d));
  req.on("end", () => {
    if (req.url.endsWith("/models")) {
      res.writeHead(200, { "content-type": "application/json" });
      res.end(JSON.stringify({ object: "list", data: [{ id: "fake-model", object: "model" }] }));
      return;
    }
    n += 1;
    const hasReprompt = /edit|apply/i.test(body) && body.includes("\"role\":\"user\"") && n > 1;
    const mode = process.env.MODE || "first-edit";
    const editMarkup = '<tool_call>\n<function=edit>\n<parameter=path>src/export.ts</parameter>\n</function>\n</tool_call>';
    const prose = "Done. Added `await write({ path: out, data })` to export.ts; tests pass.";
    const text = mode === "always-edit" ? editMarkup
      : mode === "prose" ? prose
      : n === 1 ? editMarkup : "Applied the change to src/export.ts. Tests pass.";
    appendFileSync(log, JSON.stringify({ n, hasReprompt, msgs: (body.match(/"role":"user"/g) || []).length, at: Date.now() }) + "\n");
    res.writeHead(200, { "content-type": "text/event-stream", "cache-control": "no-cache" });
    sse(res, text);
  });
}).listen(port, "127.0.0.1", () => console.log("listening", port));

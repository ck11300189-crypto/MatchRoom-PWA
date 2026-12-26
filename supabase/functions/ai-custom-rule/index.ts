// AI 自定義賽制 Edge Function：Gemini Key 只放後端 secret GEMINI_API_KEY，絕不進 App。
// 部署：supabase functions deploy ai-custom-rule；supabase secrets set GEMINI_API_KEY=...
Deno.serve(async (req) => {
  const cors = { "Access-Control-Allow-Origin": "*", "Access-Control-Allow-Headers": "authorization, apikey, content-type" };
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  try {
    const { description } = await req.json();
    if (!description || String(description).length > 500) throw new Error("description required");
    const key = Deno.env.get("GEMINI_API_KEY");
    if (!key) return Response.json({ error: "GEMINI_API_KEY not configured" }, { status: 503, headers: cors });
    const prompt = `先上網搜尋 QQ飛車／極速領域 的「${description}」賽制規則（若是具名賽制以搜尋到的正式規則為準，不要憑印象編），再轉成 JSON 規則，只回 JSON，不要說明。欄位：winnerBy("faster"|"slower")、scoreMultiplier(1-10整數)、drawRankDamage(boolean，抽名次扣血)、banWinnerClass("T"|"S"|null，贏家下一局禁車)、targetScore(整數或null)、rounds(整數或null)、plain(用繁體中文一句到三句白話說明這個賽制的完整規則，含人數/局數/計分/淘汰/決賽方式)。描述：${description}`;
    const r = await fetch(`https://generativelanguage.googleapis.com/v1beta/models/gemini-2.0-flash:generateContent?key=${key}`, {
      method: "POST", headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ contents: [{ parts: [{ text: prompt }] }], tools: [{ google_search: {} }] }),
    });
    const j = await r.json();
    const text = j?.candidates?.[0]?.content?.parts?.[0]?.text || "{}";
    const rule = JSON.parse(text.replace(/```json|```/g, "").trim());
    // 驗證夾限，避免模型回傳危險值
    rule.winnerBy = rule.winnerBy === "slower" ? "slower" : "faster";
    rule.scoreMultiplier = Math.max(1, Math.min(10, Number(rule.scoreMultiplier) || 1));
    rule.drawRankDamage = !!rule.drawRankDamage;
    rule.banWinnerClass = ["T", "S"].includes(rule.banWinnerClass) ? rule.banWinnerClass : null;
    rule.targetScore = rule.targetScore ? Math.max(1, Math.min(999, Number(rule.targetScore))) : null;
    rule.rounds = rule.rounds ? Math.max(1, Math.min(30, Number(rule.rounds))) : null;
    const plain = String(rule.plain || "").slice(0, 600); delete rule.plain;
    const searched = !!(j?.candidates?.[0]?.groundingMetadata);
    return Response.json({ rule, plain, searched }, { headers: cors });
  } catch (e) {
    return Response.json({ error: String(e?.message || e) }, { status: 400, headers: cors });
  }
});

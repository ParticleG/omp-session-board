import { expect, test } from "bun:test";
import { classify, type Turn } from "../src/followup";

function infer(answer: string, extra: Partial<Turn> = {}) {
	return classify({ id: "last", at: "2026-12-21T01:00:00Z", source: "human", answer, ...extra });
}

test("a direct decision, review or reply request needs no metadata and need not end the answer", () => {
	for (const answer of [
		"检查已完成。**请你确认是否授权部署？** 我没有改动线上服务。",
		"是否批准本次变更？范围仅限本地。",
		"你希望我保留旧配置，还是切换到新版？",
		"The patch is ready. May I deploy it? No changes are live.",
		"Which option do you prefer?",
	]) expect(infer(answer)?.kind).toBe("choice");
	for (const answer of [
		"你看看侧面和背面的服装结构有没有需要调整的地方。",
		"请你核对一下最终清单。",
		"请你评估一下资源开销。",
		"Please evaluate the draft.",
		"Could you review the draft before I publish?",
	]) expect(infer(answer)?.kind).toBe("check");
	for (const answer of ["完成后告诉我。", "请提供你的目标版本。", "Please let me know when you're done.", "What version are you using?"]) {
		expect(infer(answer)?.kind).toBe("reply");
	}
});

test("open alternatives and unfinished work are suggestions, not just question marks", () => {
	expect(infer("方案 A：保留旧版。\n方案 B：切换新版。")?.kind).toBe("choice");
	expect(infer("仓库是否可用？是否存在专用节点？这两项决定能否自动发布。")?.kind).toBe("reply");
	expect(infer("分支已分叉。建议合并后推送。")?.kind).toBe("check");
	expect(infer("分支已分叉。建议合并后推送。目前已经重新同步。")).toBeUndefined();
	expect(infer("- Option A: migrate.\n- Option B: keep the old format.")?.kind).toBe("choice");
	for (const answer of [
		"报告盘点尚未完成。附件中的金额仍未核实。",
		"构建失败，暂时无法继续。",
		"The deployment failed.",
		"The deployment failed because permission was denied.",
		"The issue is not yet resolved.",
		"I am blocked by missing permissions.",
		"The report is not yet complete.",
	]) expect(infer(answer)?.kind).toBe("resume");
});

test("a proposed evaluation needs a prediction about the same subject", () => {
	const recap = "已完成社区监控方案调研。下一步评估 Beszel 和轻量化 Netdata 的资源开销及故障取证能力。";
	const prediction = "那就先评估一下 Beszel 和 Netdata 吧。";
	const answer = "我建议下一步重点评估 Beszel 和 Netdata。本轮仅做社区调研，没有部署。";
	expect(infer(answer, { recap, prediction })).toEqual({
		kind: "check", reason: "下一步评估 Beszel 和轻量化 Netdata 的资源开销及故障取证能力。", recap, prediction,
	});
	expect(infer("I recommend comparing storage engines.", { prediction: "Let's compare storage engines." })?.kind).toBe("check");
	expect(infer("建议评估内存占用。", { prediction: "先评估内存吧。" })?.kind).toBe("check");
	expect(infer(answer, { recap })).toBeUndefined();
	expect(infer(answer, { prediction: "继续。" })).toBeUndefined();
	expect(infer(answer, { recap, prediction: "不要评估 Beszel 了。" })).toBeUndefined();
	expect(infer(answer, { recap, prediction: "先评估一下缓存失效吧。" })).toBeUndefined();
	expect(infer("调研结束。", { recap, prediction })).toBeUndefined();
	expect(infer("下一步再说。", { recap, prediction })).toBeUndefined();
	expect(infer("我建议评估 Redis。", { recap, prediction })).toBeUndefined();
});

test("ignore examples, rhetorical headings, greetings and optional or resolved work", () => {
	for (const answer of [
		"## 是否允许部署？\n部署开关默认关闭。",
		"### What should I do next?\nNo action required.",
		"你好，需要我帮你做什么？", "How can I help you today?", "接下来怎么办？", "要不要继续？",
		"你好，你希望我帮你做什么？", "How may I assist you?", "What should I do next?",
		"示例：请确认是否授权部署？", "原文写着：“请你确认是否授权部署？”", "> Please approve this change.",
		"写成 `完成后告诉我` 即可。", "```txt\n是否批准本次更新？\n```", "~~~\nPlease choose one.\n~~~",
		"本轮已完成。如果你愿意，我可以再继续优化。", "完成了。如需调整，请告诉我。",
		"Done. If you want, please send more examples.", "已完成，不需要你确认。",
		"方案 A 和方案 B 均已对比，最终选择方案 B。", "测试失败。修正后已经通过。",
		"The build failed. The retry succeeded.", "没有未完成的任务。", "部署失败的问题已修复。",
	]) expect(infer(answer)).toBeUndefined();
});

test("don't assign another agent's or an external service's work to the human", () => {
	for (const answer of [
		"已交给主会话，请确认是否部署。", "请父代理完成后告诉我。", "Please ask the parent agent to review it.",
		"发布尚未完成，正在等待 CI 返回结果。", "Blocked on the upstream service.",
		"Deployment is blocked by an external service.",
	]) expect(infer(answer)).toBeUndefined();
	expect(infer("请确认是否部署？", { source: "automation" })).toBeUndefined();
	expect(infer("收到，已转发。", { source: "relay" })).toBeUndefined();
	expect(infer("User approval received.", { source: "relay" })).toBeUndefined();
	expect(infer("请你检查结果，完成后告诉我。", { source: "relay" })).toBeUndefined();
	expect(infer("仍需用户授权部署。", { source: "relay" })?.kind).toBe("choice");
	expect(infer("不需要用户授权。", { source: "relay" })).toBeUndefined();
	expect(infer("需要用户验收界面。", { source: "relay" })?.kind).toBe("check");
	expect(infer("已回交根会话，请确认合入。")).toBeUndefined();
	expect(infer("功能已经完成。\n| 更改 | 受阻时给出诊断 |\n提交已回交主线负责人。")).toBeUndefined();
	expect(infer("已完成。\n| 变更记录 | 构建失败时保留日志 |")).toBeUndefined();
});

test("only the bounded edges are evidence and must not form a request across the gap", () => {
	const padding = "空".repeat(600);
	expect(infer(`${padding}\n\`\`\`txt\n${padding}\n请你检查结果。\n\`\`\`\n演示结束。`)).toBeUndefined();
	expect(infer(`请你确认是否上线？${padding}`)?.kind).toBe("choice");
	expect(infer(`${padding}。请你检查结果。`)?.kind).toBe("check");
	expect(infer(`${"空".repeat(180)}请你确认是否上线？${"空".repeat(340)}`)).toBeUndefined();
	expect(infer(`${"空".repeat(179)}请${padding}确认结果。${"空".repeat(335)}`)).toBeUndefined();
});

test("only safe, short, relevant native notes can supply the preview", () => {
	const answer = "请你确认是否授权部署 /private/secret。";
	for (const draft of ["PIN：1234", "OTP: 123 456", "临时号码 235 687"]) {
		expect(infer(answer, { prediction: draft })?.prediction).toBeUndefined();
	}
	expect(infer(answer, { recap: "检查完成。待确认是否部署。" })?.reason).toBe("待确认是否部署。");
	const fallback = infer(answer, { recap: "社区调研已经完成。已授权测试。" });
	expect(fallback?.reason).toMatch(/选择|授权/);
	expect(fallback?.reason).not.toContain("调研");
	expect(infer("Please approve the rollout to foo.internal.")?.reason).toContain("approval");
	for (const sensitive of ["/Users/me/key", "C:\\private", "https://example.org", "api_key=123", "令牌 abc", "Bearer abc", "sk-secret123", "a@b.org", "a".repeat(500)]) {
		const result = infer(answer, { recap: `待确认是否部署 ${sensitive}`, prediction: `授权 ${sensitive}` });
		expect(result).toEqual({ kind: "choice", reason: fallback!.reason });
	}
});

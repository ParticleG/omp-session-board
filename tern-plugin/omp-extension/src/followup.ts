// Local suggestions only. The answer is evidence, never display text.
export interface Turn {
	id: string;
	at: string;
	answer: string;
	recap?: string;
	prediction?: string;
	source: "human" | "relay" | "automation" | "unknown";
}

export interface Hint {
	kind: "reply" | "choice" | "resume" | "check";
	reason: string;
	recap?: string;
	prediction?: string;
}

type Kind = Hint["kind"];
const labels: Record<Kind, [string, string]> = {
	reply: ["可能需要你回复", "A reply may be needed"],
	choice: ["可能需要你选择或授权", "A decision or approval may be needed"],
	resume: ["有未完成的工作可继续", "Unfinished work to revisit"],
	check: ["有内容可检查或评估", "Something to review or evaluate"],
};

function sentences(text: string): string[] {
	return text.split(/(?<=[。！？!?；;])|(?<=\.)\s+|\n+/).map(s => s.trim()).filter(Boolean);
}

function prose(answer: string): string[] {
	// A gap is a sentence boundary: never manufacture a request by joining the edges.
	const clipped = answer.length > 520;
	const start = clipped ? answer.length - 340 : 0;
	let tail = answer.slice(start);
	// A closing fence in the tail may belong to a block opened in the gap.
	if (clipped && (answer.includes("```") || answer.includes("~~~"))) {
		for (const m of answer.matchAll(/(```|~~~)[\s\S]*?(?:\1|$)/g)) {
			if (m.index >= start) break;
			const end = m.index + m[0].length;
			if (end > start) tail = answer.slice(end);
		}
	}
	const strip = (s: string) => s.replace(/(```|~~~)[\s\S]*?(?:\1|$)/g, " ");
	const edges = clipped ? `${strip(answer.slice(0, 180))}\n${strip(tail)}` : strip(tail);
	return sentences(edges
		.replace(/^\s*(?:#{1,6}\s|>|(?:示例|例子|例如|example)\s*[:：]).*$/gim, "")
		.replace(/`[^`\n]*`|“[^”]*”|「[^」]*」|『[^』]*』|"[^"\n]*"|(?:^|\s)'[^'\n]+'/g, " ")
		.replace(/\*\*|__|^\s*(?:[-*+] |\d+[.)] )/gm, ""));
}

const optional = /(?:如果|若)(?:你|您|有|还|需|想)|如需|(?:^|[，,])有需要|可选[:：]|不(?:必|需要|用)你|无需|不用回复|\b(?:optional|if (?:you|needed|desired)|feel free|no need|don't need|do not need)\b/i;
const greeting = /(?:帮你|帮您|我能|我可以).{0,8}(?:做什么|帮什么|帮忙)|\b(?:how (?:can|may) I (?:help|assist)|what can I do for you)\b/i;
const handoff = /[主根](?:会话|代理|线程)|父(?:会话|代理|进程)|上级代理|转交|已转发|\b(?:parent|main|root) (?:agent|session)|\bhanded off\b/i;
const human = /(?:需要?|等待?|请|由)(?:最终)?用户(?:来|本人)?(?:确认|选择|批准|授权|回复|检查|评估|验收|审阅)|\b(?:user|human) (?:must |needs to |to )(?:approve|confirm|choose|decide|reply|review|evaluate)|\b(?:need(?:s)?|awaiting|waiting for) (?:the )?user(?:'s)? approval\b/i;
const negated = /不(?:再)?(?:需要?|必|用)(?:用户|你|您)|不(?:再)?等(?:待)?用户|\b(?:does not|doesn't|no longer|not) (?:need|require|await|wait)\w*\b/i;
const decision = /选择|选哪|确认是否|批准|授权|同意|决定|二选一|\b(?:choose|pick|decide|approve|approval|authorize|prefer|permission|whether)\b/i;
const review = /检查|看看|看一下|核对|核实|复核|审阅|验收|验证|评估|\b(?:review|check|verify|evaluate|assess|test)\b/i;
const reply = /回复|回答|提供|告[诉知]|补充|确认|\b(?:reply|answer|provide|confirm|send|tell|let me know)\b/i;

const askZh = /(?:请|麻烦|需要你|等你)(?:你|您)?(?:先|再|帮我|帮忙)?(?:确认|选择|选一个|批准|授权|决定|同意|检查|看看|看一下|核对|核实|复核|审阅|评估|验收|验证|回复|回答|提供|告知|告诉我|补充)/;
const askEn = /(?:^|[,;:]\s*)(?:please |(?:can|could|would|will) you (?:please )?)(?:choose|pick|decide|approve|authorize|review|evaluate|assess|check|verify|confirm|reply|answer|provide|send|tell me|let me know|take a look)\b/i;
const reviewRequest = /(?:你|您)(?:来|先|再)?(?:看看|看一下|确认一下|检查一下)/;
const followThrough = /(?:完成|弄好|结束|做完|处理完|好)后(?:请)?(?:告诉我|通知我|回复我)|\blet me know (?:when|once|after)\b/i;
const choiceZh = /(?:^|[，,:：])\s*(?:是否(?:批准|授权|允许|同意)|(?:你|您)?(?:想选|要选|选哪|更?倾向|更喜欢|希望我|要我)|可以(?:由我|让我|开始|执行|部署|发布|提交))|(?:你|您).{0,24}还是/;
const choiceEn = /(?:^|[,;:]\s*)(?:should I|shall I|may I|can I (?:deploy|publish|proceed|merge)|do you (?:approve|authorize|prefer)|which .{0,30}(?:would|do) you|would you prefer)\b/i;

function request(s: string): Kind | undefined {
	if (human.test(s) || askZh.test(s) || askEn.test(s) || reviewRequest.test(s) || followThrough.test(s)) {
		if (decision.test(s)) return "choice";
		if (review.test(s) || reviewRequest.test(s) || /take a look/i.test(s)) return "check";
		return "reply";
	}
	if (!/[?？]$/.test(s)) return;
	if (choiceZh.test(s) || choiceEn.test(s)) return "choice";
	if (/(?:你|您)(?:用的|使用的|希望的|需要的|说的|指的)|\b(?:what|where|when|how many) .{0,35}\b(?:your|do you|are you|did you)\b/i.test(s)) return "reply";
}

const pendingZh = /(?:尚|仍|还|暂)(?:然)?(?:未|没(?:有)?)(?:完成|解决|核实|验证|修复|通过|做完|确认)|未完成|(?:无法|未能)(?:继续|完成|执行|验证)|受阻|卡在|被阻塞|(?:任务|执行|构建|部署|运行|测试|验证|安装|请求)失败/;
const pendingEn = /\b(?:unfinished|incomplete|blocked|not (?:yet )?(?:finished|done|complete[d]?|verified|resolved)|could(?:n't| not) (?:finish|complete|verify)|failed(?: to \w+| because| due to|(?=[.!;]?$)))\b/i;
const external = /(?:等待?|在等|等候)\s*(?:外部|第三方|对方|服务|审批|审核|回调|队列|其他|另一个|上游|构建|流水线|CI)|\b(?:waiting (?:for|on)|blocked (?:by|on|until)) (?:(?:the|an?) )?(?:ci|pipeline|external|upstream|another|service|third.party|build|vendor)\b/i;
const resolved = /已(?:经)?(?:全部)?(?:完成|解决|修复|通过|选定|选择|采用|决定)|(?:最终|改为)(?:选择|采用)|\b(?:resolved|fixed|succeeded|chose|selected|decided on|completed)\b/i;

function unfinished(s: string): boolean {
	if (/(?:没有|无|不存在)未完成|不再受阻|\b(?:not|never|no longer) (?:blocked|incomplete)\b/i.test(s)) return false;
	return pendingZh.test(s) || pendingEn.test(s);
}

const evaluation = /评估|对比|比较|测量|实测|\b(?:evaluat|assess|compar|benchmark|measur)\w*\b/i;
const proposal = /建议|推荐|\b(?:recommend|suggest)\b/i;

// Agreement on a verb alone (or a generic predicted “continue”) isn't evidence.
function sameTopic(s: string, prediction: string): boolean {
	const subject = s.toLowerCase().replace(/下一步|建议|推荐|重点|评估|对比|比较|测量|实测|一下|\b(?:next|step|recommend|suggest|the|and|that|this|with|evaluat\w*|assess\w*|compar\w*|benchmark\w*|measur\w*)\b/g, " ");
	for (const match of subject.matchAll(/\b[a-z][\w-]{2,}\b|(?=(\p{Script=Han}{2}))/gu)) {
		if (prediction.includes(match[1] ?? match[0])) return true;
	}
	return false;
}

// Drop the entire field rather than trying to mask part of a secret or path.
function detail(value: string | undefined, limit: number): string | undefined {
	if (!value || value.length > limit) return;
	if (/\b(?:pin|otp|totp|passcode|security code)\b|(?:\d[ -]?){5}\d/i.test(value)) return;
	if (/[^\p{L}\p{N} ，。；：？！、（）,.?!;:()'’\-\n]/u.test(value)) return;
	if (/token|secret|password|passwd|passphrase|credential|bearer|cookie|api[ -]?key|(?:access|private|ssh) key|\b(?:auth(?:orization)?|key)\s*[:：]|密钥|密码|口令|凭据|令牌|验证码/i.test(value)) return;
	if (/[a-z\d-]{20}|\d{5}|[a-z\d]\.[a-z\d]|(?:sk|pk|ghp)-/i.test(value)) return;
	return value.trim() || undefined;
}

// Metadata can echo the answer. Don't turn those excerpts into previews.
export function safeDetail(answer: string, value: string | undefined, limit: number) {
	const text = detail(value, limit);
	if (!text || sentences(text).some(s => answer.includes(s)) || sentences(answer).some(s => text.includes(s))) return;
	return text;
}

export function classify(turn: Turn): Hint | undefined {
	if (turn.source === "automation") return;
	const lines = prose(turn.answer).filter(s => !optional.test(s) && !negated.test(s) && !handoff.test(s) && !greeting.test(s));
	if (!lines.length) return;
	const recap = safeDetail(turn.answer, turn.recap, 300);
	const prediction = safeDetail(turn.answer, turn.prediction, 180);
	const notes = recap ? sentences(recap).filter(s =>
		s.length <= 80 && !optional.test(s) && !negated.test(s) && !handoff.test(s) && !resolved.test(s)
		&& !/已(?:经)?(?:批准|授权|确认|检查|核实|回复)|\b(?:approved|confirmed|reviewed)\b/i.test(s)) : [];
	function hint(kind: Kind, evidence: string, note?: string): Hint {
		const reason = note ?? labels[kind][/\p{Script=Han}/u.test(evidence) ? 0 : 1];
		return { kind, reason, ...(recap && { recap }), ...(prediction && { prediction }) };
	}
	for (const s of lines) {
		// In a relay “you” can mean another agent, not the person at the board.
		if (turn.source === "relay" && !human.test(s)) continue;
		const kind = request(s);
		if (kind) {
			const cue = kind === "choice" ? decision : kind === "check" ? review : reply;
			return hint(kind, s, notes.find(n => cue.test(n)));
		}
	}
	if (turn.source === "relay" || lines.some(s => external.test(s) || /已(?:完成)?回交|已交付给|交由主线|已提交给/.test(s))) return;
	// A list of unanswered prerequisites can be a request without “please”.
	const questions = lines.filter(s => /[?？]$/.test(s) && /是否|能否|有没有|可否/.test(s));
	if (questions.length >= 2 && lines.some(s => /需要确认|待确认|需要补充|(?:这|以上).{0,6}(?:项|点|问题)(?:将)?决定/.test(s))) {
		return hint("reply", questions[0]!, notes.find(n => reply.test(n)));
	}
	const divergence = lines.find(s => /分叉|分歧|diverged|领先\s*\d+.{0,8}落后\s*\d+/i.test(s));
	if (divergence && lines.some(s => proposal.test(s) && /合并|变基|merge|rebase/i.test(s))
		&& !lines.some(s => /已(?:经)?(?:重新)?(?:合并|同步|对齐)|已解决分叉/.test(s))) {
		return hint("check", divergence, notes.find(n => /合并|变基|merge|rebase/i.test(n)));
	}
	const first = lines.find(s => /(?:方案|选项|\boption)\s*A\b/i.test(s));
	if (first && lines.some(s => /(?:方案|选项|\boption)\s*B\b/i.test(s)) && !lines.some(s => resolved.test(s))) {
		return hint("choice", first, notes.find(n => decision.test(n)));
	}
	for (let i = lines.length - 1; i >= 0; i--) {
		const s = lines[i]!;
		if (/受阻时|失败时|失败后|未完成时|(?:when|if) (?:it )?fail/i.test(s)) continue;
		if (resolved.test(s) && !/但|仍|尚|还没|\b(?:but|still|not)\b/i.test(s)) break;
		if (unfinished(s)) return hint("resume", s, notes.find(unfinished));
	}
	if (!prediction || !evaluation.test(prediction) || /不用|不再|不要|别评估|\b(?:not|don't|skip)\b/i.test(prediction)) return;
	const suggestion = lines.find(s => proposal.test(s) && evaluation.test(s) && !/不建议|不推荐|don't recommend|not recommend/i.test(s));
	if (!suggestion) return;
	const target = prediction.toLowerCase();
	if (!sameTopic(suggestion, target)) return;
	const note = notes.find(n => evaluation.test(n) && sameTopic(n, target) && sameTopic(n, suggestion.toLowerCase()));
	return hint("check", suggestion, note);
}

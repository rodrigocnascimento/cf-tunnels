import type {ActivityLogEvent, CapabilityData, Health, HostnamePlan, HostnameRemovalPlan, Inventory, JsonResponse, ServiceCheckData, ZoneContext, ZoneInventory, ZoneRemovalPlan, ZoneUse} from "./contracts.js";
import {activityDetails} from "./activity.js";

export interface ProcessRunner {
	run(args: string[], stdin?: string): Promise<{exitCode: number; stdout: string; stderr: string}>;
}

export class BunProcessRunner implements ProcessRunner {
	constructor(private readonly binary = process.env.CFTUNNEL_BIN ?? "cftunnel") {}

	async run(args: string[], stdin?: string) {
		const process = Bun.spawn([this.binary, ...args], {stdin: stdin === undefined ? "ignore" : "pipe", stdout: "pipe", stderr: "pipe", env: {...Bun.env, CFTUNNEL_TUI_CONTEXT: "1"}});
		if (stdin !== undefined) { const input = process.stdin; if (!input) throw new Error("cftunnel stdin pipe could not be opened"); input.write(stdin); input.end(); }
		const [stdout, stderr, exitCode] = await Promise.all([
			new Response(process.stdout).text(),
			new Response(process.stderr).text(),
			process.exited,
		]);
		return {exitCode, stdout, stderr};
	}
}

export interface TuiOperations {
	capabilities(): Promise<CapabilityData>;
	serviceCheck?(): Promise<ServiceCheckData>;
	zoneCurrent(): Promise<ZoneContext>;
	zoneList(): Promise<ZoneInventory>;
	zoneUse(zone: string): Promise<ZoneUse>;
	hostnamePlan(zone: string, hostname: string, type: HostnamePlan["type"], service: string, originServerName?: string | null, verifyTls?: boolean): Promise<HostnamePlan>;
	hostnameRemovePlan?(zone: string, hostname: string): Promise<HostnameRemovalPlan>;
	zoneRemovePlan?(zone: string): Promise<ZoneRemovalPlan>;
	activity?(): Promise<{events: ActivityLogEvent[]; warnings: string[]}>;
	writeActivity?(event: Omit<ActivityLogEvent, "schema_version" | "timestamp"> & {timestamp?: string}): Promise<void>;
	takeObservabilityWarning?(): string | null;
	list(zone?: string | null): Promise<Inventory>;
	health(name?: string, zone?: string | null): Promise<Health>;
}

export class CftunnelOperations implements TuiOperations {
	private observabilityWarning: string | null = null;
	constructor(private readonly runner: ProcessRunner = new BunProcessRunner()) {}

	takeObservabilityWarning() {
		const warning = this.observabilityWarning;
		this.observabilityWarning = null;
		return warning;
	}

	async capabilities() {
		return this.call<CapabilityData>("capabilities", ["capabilities", "--output", "json"]);
	}

	async serviceCheck() {
		return this.call<ServiceCheckData>("service.check", ["service", "check", "--output", "json"]);
	}

	async zoneCurrent() {
		return this.call<ZoneContext>("zone.current", ["zone", "current", "--output", "json"]);
	}

	async zoneList() {
		return this.call<ZoneInventory>("zone.list", ["zone", "list", "--output", "json"]);
	}

	async zoneUse(zone: string) {
		return this.call<ZoneUse>("zone.use", ["zone", "use", zone, "--output", "json"]);
	}

	async hostnamePlan(zone: string, hostname: string, type: HostnamePlan["type"], service: string, originServerName?: string | null, verifyTls = true) {
		const tlsArgs = service.startsWith("https://") ? [verifyTls ? "--verify-tls" : "--no-tls-verify", ...(originServerName ? ["--origin-server-name", originServerName] : [])] : [];
		return this.call<HostnamePlan>("hostname.add.plan", ["--zone", zone, "add", "--hostname", hostname, "--type", type, "--service", service, ...tlsArgs, "--plan", "--output", "json"]);
	}

	async hostnameRemovePlan(zone: string, hostname: string) {
		return this.call<HostnameRemovalPlan>("hostname.remove.plan", ["--zone", zone, "hostname", "remove", "--hostname", hostname, "--plan", "--output", "json"]);
	}

	async zoneRemovePlan(zone: string) {
		return this.call<ZoneRemovalPlan>("zone.remove.plan", ["zone", "remove", zone, "--plan", "--output", "json"]);
	}

	async activity() {
		return this.call<{events: ActivityLogEvent[]; warnings: string[]}>("log.query", ["log", "query", "--limit", "40", "--order", "desc", "--output", "json"]);
	}

	async writeActivity(event: Omit<ActivityLogEvent, "schema_version" | "timestamp"> & {timestamp?: string}) {
		const result = await this.runner.run(["log", "write", "--stdin-json"], JSON.stringify(event));
		if (result.exitCode !== 0) throw new Error("activity event could not be persisted");
	}

	async list(zone: string | null = null) {
		return this.call<Inventory>("tunnel.list", [...scopeArgs(zone), "list", "--output", "json"]);
	}

	async health(name?: string, zone?: string | null) {
		const nameArgs = name ? ["--name", name] : [];
		return this.call<Health>("tunnel.health", [...scopeArgs(zone ?? null), "health", ...nameArgs, "--output", "json"]);
	}

	private async call<T>(operation: string, args: string[]): Promise<T> {
		const result = await this.runner.run(args);
		const warning = result.stderr.split("\n").find(line => /observability warning:/i.test(line));
		if (warning) this.observabilityWarning = warning.trim();
		if (result.exitCode !== 0) {
			throw new Error(activityDetails(result.stderr).join("\n") || `cftunnel ${operation} failed with exit ${result.exitCode}`);
		}
		let parsed: unknown;
		try {
			parsed = JSON.parse(result.stdout);
		} catch {
			throw new Error(`cftunnel ${operation} returned invalid JSON`);
		}
		if (!isEnvelope(parsed, operation)) {
			throw new Error(`cftunnel returned an incompatible response for ${operation}`);
		}
		return parsed.data as T;
	}
}

function scopeArgs(zone: string | null): string[] {
	return zone === null ? ["--all-zones"] : ["--zone", zone];
}

function isEnvelope(value: unknown, operation: string): value is JsonResponse<unknown> {
	if (typeof value !== "object" || value === null) return false;
	const response = value as Partial<JsonResponse<unknown>>;
	return response.schema_version === 1 && response.operation === operation && response.ok === true && "data" in response && Array.isArray(response.warnings);
}

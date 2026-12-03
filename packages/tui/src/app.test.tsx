import {afterEach, expect, test} from "bun:test";
import {cleanup, render} from "ink-testing-library";
import {App} from "./app.js";
import type {TuiOperations} from "./operations.js";

const originTls = {server_name: null, verify: true, configured: false};

afterEach(cleanup);

function frame(view: ReturnType<typeof render>): string {
	return view.lastFrame() ?? "";
}

// Mounting refreshes once with no Scope and again once the first zone becomes
// active, and every refresh clears the message banner. Wait for a condition
// instead of assuming a fixed delay, so a press can't land inside that startup
// cycle on a slower machine.
async function waitUntil(predicate: () => boolean, timeoutMs = 2000): Promise<void> {
	const deadline = Date.now() + timeoutMs;
	while (!predicate() && Date.now() < deadline) await new Promise(resolve => setTimeout(resolve, 10));
}

test("renders the Ink operational view from contract data", async () => {
	const client: TuiOperations = {
		capabilities: async () => ({application_version: "0.6.0", operations: {}}),
		zoneCurrent: async () => ({default_zone: "example.com"}),
		zoneList: async () => ({default_zone: "example.com", zones: [{name: "example.com", is_default: true, tunnel_count: 1, route_count: 1, credential: {state: "ready", cert_present: true, cert_mode: "600", metadata_present: true, metadata_mode: "600"}}, {name: "other.example", is_default: false, tunnel_count: 0, route_count: 0, credential: {state: "missing", cert_present: false, cert_mode: null, metadata_present: false, metadata_mode: null}}]}),
		zoneUse: async zone => ({zone, persisted: true, directory_created: true}),
		hostnamePlan: async (zone, hostname, type, service) => ({zone, hostname, type, service, tunnel_name: "example-com-http", unit: "cloudflared@example.com_example-com-http.service", yaml: "/tmp/example.yml", existing_tunnel: false, existing_hostname: false, restart_required: false, origin_tls: originTls, dns: {mode: "automatic"}, privilege: {sudo_required: false}}),
		list: async zone => ({scope_zone: zone ?? null, listed_at: "2026-09-25T00:00:00Z", tunnels: zone === "example.com" ? [{zone: "example.com", name: "api", uuid: "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa", unit: "cloudflared@example.com_api.service", status: "active", boot_state: "enabled", config: {yaml: {present: true, mode: "600"}, credential: {present: true, mode: "600"}, issues: []}, routes: [{hostname: "api.example.com", service: "http://localhost:3000"}]}] : []}),
		health: async () => ({scope_zone: "example.com", checked_at: "2026-09-25T00:00:00Z", tunnels: []}),
	};
	const view = render(<App client={client}/>);
	await new Promise(resolve => setTimeout(resolve, 20));
	expect(view.lastFrame()).toContain("CFTUNNEL");
	expect(view.lastFrame()).not.toContain("All local zones");
	expect(view.lastFrame()).toContain("Scope: example.com");
	expect(view.lastFrame()).toContain("v0.6.0");
	expect(view.lastFrame()).toContain("example.com");
	view.stdin.write("\t");
	await new Promise(resolve => setTimeout(resolve, 20));
	expect(view.lastFrame()).toContain("DETAILS · api");
});

test("confirms a Scope change before persisting the CLI default zone", async () => {
	const used: string[] = [];
	const client: TuiOperations = {
		capabilities: async () => ({application_version: "0.12.0", operations: {}}),
		zoneCurrent: async () => ({default_zone: used.at(-1) ?? "one.example"}),
		zoneList: async () => ({default_zone: used.at(-1) ?? "one.example", zones: ["one.example", "two.example"].map((name, index) => ({name, is_default: index === 0, tunnel_count: 0, route_count: 0, credential: {state: "ready" as const, cert_present: true, cert_mode: "600", metadata_present: true, metadata_mode: "600"}}))}),
		zoneUse: async zone => { used.push(zone); return {zone, persisted: true, directory_created: true}; },
		hostnamePlan: async (zone, hostname, type, service) => ({zone, hostname, type, service, tunnel_name: "one-example-http", unit: "cloudflared@one.example_one-example-http.service", yaml: "/tmp/example.yml", existing_tunnel: false, existing_hostname: false, restart_required: false, origin_tls: originTls, dns: {mode: "automatic"}, privilege: {sudo_required: false}}),
		list: async zone => ({scope_zone: zone ?? null, listed_at: "2026-09-25T00:00:00Z", tunnels: []}),
		health: async () => ({scope_zone: "one.example", checked_at: "2026-09-25T00:00:00Z", tunnels: []}),
	};
	const view = render(<App client={client}/>);
	await new Promise(resolve => setTimeout(resolve, 20));
	view.stdin.write("\u001B[C");
	await new Promise(resolve => setTimeout(resolve, 20));
	expect(view.lastFrame()).not.toContain("CHANGE ACTIVE ZONE");
	expect(view.lastFrame()).toContain("two.example");
	expect(used).toEqual([]);
	view.stdin.write("\r");
	await new Promise(resolve => setTimeout(resolve, 20));
	expect(view.lastFrame()).toContain("CHANGE ACTIVE ZONE");
	view.stdin.write("\u001B");
	await new Promise(resolve => setTimeout(resolve, 20));
	expect(used).toEqual([]);
	view.stdin.write("\r");
	await new Promise(resolve => setTimeout(resolve, 20));
	view.stdin.write(" ");
	await new Promise(resolve => setTimeout(resolve, 20));
	expect(view.lastFrame()).toContain("[x] Do not ask again in this session");
	view.stdin.write("\r");
	await new Promise(resolve => setTimeout(resolve, 30));
	expect(used).toEqual(["two.example"]);
	expect(view.lastFrame()).toContain("Scope: two.example");
});

test("registers a new zone before requesting its interactive login", async () => {
	const registered = ["one.example"];
	const used: string[] = [];
	const logins: string[] = [];
	const client: TuiOperations = {
		capabilities: async () => ({application_version: "0.12.0", operations: {}}),
		zoneCurrent: async () => ({default_zone: registered.at(-1) ?? null}),
		zoneList: async () => ({default_zone: registered.at(-1) ?? null, zones: registered.map(name => ({name, is_default: name === registered.at(-1), tunnel_count: 0, route_count: 0, credential: {state: "missing" as const, cert_present: false, cert_mode: null, metadata_present: false, metadata_mode: null}}))}),
		zoneUse: async zone => { if (!registered.includes(zone)) registered.push(zone); used.push(zone); return {zone, persisted: true, directory_created: true}; },
		hostnamePlan: async (zone, hostname, type, service) => ({zone, hostname, type, service, tunnel_name: "one-example-http", unit: "cloudflared@one.example_one-example-http.service", yaml: "/tmp/example.yml", existing_tunnel: false, existing_hostname: false, restart_required: false, origin_tls: originTls, dns: {mode: "automatic"}, privilege: {sudo_required: false}}),
		list: async zone => ({scope_zone: zone ?? null, listed_at: "2026-09-25T00:00:00Z", tunnels: []}),
		health: async () => ({scope_zone: "one.example", checked_at: "2026-09-25T00:00:00Z", tunnels: []}),
	};
	const view = render(<App client={client} onLogin={async zone => { logins.push(zone); }}/>);
	await new Promise(resolve => setTimeout(resolve, 20));
	view.stdin.write("a");
	await new Promise(resolve => setTimeout(resolve, 20));
	expect(view.lastFrame()).toContain("ADD CLOUDFLARE ZONE");
	view.stdin.write("two.example");
	await new Promise(resolve => setTimeout(resolve, 20));
	view.stdin.write("\r");
	await new Promise(resolve => setTimeout(resolve, 20));
	expect(view.lastFrame()).toContain("ADD ZONE AND LOGIN");
	expect(used).toEqual([]);
	view.stdin.write("\r");
	await new Promise(resolve => setTimeout(resolve, 30));
	expect(used).toEqual(["two.example"]);
	expect(logins).toEqual(["two.example"]);
	expect(view.lastFrame()).toContain("Scope: two.example");
	view.stdin.write("l");
	await new Promise(resolve => setTimeout(resolve, 20));
	expect(view.lastFrame()).toContain("LOGIN TO ACTIVE ZONE");
	view.stdin.write("\r");
	await new Promise(resolve => setTimeout(resolve, 20));
	expect(logins).toEqual(["two.example", "two.example"]);
});

test("plans and hands off a hostname addition only after explicit approval", async () => {
	const planned: string[] = [];
	const applied: string[] = [];
	const client: TuiOperations = {
		capabilities: async () => ({application_version: "0.14.0", operations: {}}),
		zoneCurrent: async () => ({default_zone: "example.com"}),
		zoneList: async () => ({default_zone: "example.com", zones: [{name: "example.com", is_default: true, tunnel_count: 1, route_count: 0, credential: {state: "ready", cert_present: true, cert_mode: "600", metadata_present: true, metadata_mode: "600"}}]}),
		zoneUse: async zone => ({zone, persisted: true, directory_created: true}),
		hostnamePlan: async (zone, hostname, type, service) => { planned.push(`${zone}/${hostname}/${type}/${service}`); return {zone, hostname, type, service, tunnel_name: "example-com-http", unit: "cloudflared@example.com_example-com-http.service", yaml: "/tmp/example.yml", existing_tunnel: true, existing_hostname: false, restart_required: true, origin_tls: originTls, dns: {mode: "automatic"}, privilege: {sudo_required: false}}; },
		list: async zone => ({scope_zone: zone ?? null, listed_at: "2026-09-25T00:00:00Z", tunnels: []}),
		health: async () => ({scope_zone: "example.com", checked_at: "2026-09-25T00:00:00Z", tunnels: []}),
	};
	const view = render(<App client={client} onApplyHostname={async request => { applied.push(request.hostname); }}/>);
	await new Promise(resolve => setTimeout(resolve, 20));
	view.stdin.write("n");
	await new Promise(resolve => setTimeout(resolve, 20));
	expect(view.lastFrame()).toContain("ADD HOSTNAME");
	view.stdin.write("app");
	await new Promise(resolve => setTimeout(resolve, 20));
	view.stdin.write("\r");
	await new Promise(resolve => setTimeout(resolve, 20));
	view.stdin.write("\r");
	await new Promise(resolve => setTimeout(resolve, 20));
	view.stdin.write("http://localhost:3000");
	await new Promise(resolve => setTimeout(resolve, 20));
	view.stdin.write("\r");
	await new Promise(resolve => setTimeout(resolve, 30));
	expect(planned).toEqual(["example.com/app.example.com/http/http://localhost:3000"]);
	expect(view.lastFrame()).toContain("ADD HOSTNAME PLAN");
	expect(applied).toEqual([]);
	view.stdin.write("\r");
	await new Promise(resolve => setTimeout(resolve, 20));
	expect(applied).toEqual(["app.example.com"]);
});

test("renders persistent activity results from external operations", async () => {
	const client: TuiOperations = {
		capabilities: async () => ({application_version: "0.14.0", operations: {}}),
		zoneCurrent: async () => ({default_zone: null}),
		zoneList: async () => ({default_zone: null, zones: []}),
		zoneUse: async zone => ({zone, persisted: true, directory_created: true}),
		hostnamePlan: async () => { throw new Error("not used"); },
		list: async () => ({scope_zone: null, listed_at: "2026-09-25T00:00:00Z", tunnels: []}),
		health: async () => ({scope_zone: null, checked_at: "2026-09-25T00:00:00Z", tunnels: []}),
	};
	const view = render(<App client={client} activity={[{at: "12:00:00", level: "error", message: "Hostname app.example.com failed (exit 1).", details: ["error: Cloudflare returned JSON in an unexpected shape"]}]}/>);
	await new Promise(resolve => setTimeout(resolve, 20));
	expect(view.lastFrame()).toContain("ACTIVITY");
	expect(view.lastFrame()).toContain("Hostname app.example.com failed (exit 1).");
	expect(view.lastFrame()).toContain("PERSISTENT LOCAL LOG");
});

test("explains why a tunnel with no local hostnames has nothing to remove", async () => {
	let inventoryLoads = 0;
	const client: TuiOperations = {
		capabilities: async () => ({application_version: "0.19.1", operations: {}}),
		zoneCurrent: async () => ({default_zone: "example.com"}),
		zoneList: async () => ({default_zone: "example.com", zones: [{name: "example.com", is_default: true, tunnel_count: 1, route_count: 0, credential: {state: "ready", cert_present: true, cert_mode: "600", metadata_present: true, metadata_mode: "600"}}]}),
		zoneUse: async zone => ({zone, persisted: true, directory_created: true}),
		hostnamePlan: async () => { throw new Error("not used"); },
		list: async zone => { inventoryLoads += 1; return {scope_zone: zone ?? null, listed_at: "2026-09-25T00:00:00Z", tunnels: [{zone: "example.com", name: "example-com-http", uuid: "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa", unit: "cloudflared@example.com_example-com-http.service", status: "active", boot_state: "enabled", config: {yaml: {present: true, mode: "600"}, credential: {present: true, mode: "600"}, issues: []}, routes: []}]}; },
		health: async () => ({scope_zone: "example.com", checked_at: "2026-09-25T00:00:00Z", tunnels: []}),
	};
	const view = render(<App client={client}/>);
	await waitUntil(() => inventoryLoads >= 2);
	view.stdin.write("x");
	await waitUntil(() => frame(view).includes("nothing to remove"));
	expect(frame(view)).not.toContain("REMOVE HOSTNAME");
	expect(frame(view)).toContain("example-com-http has no hostnames in the local configuration; nothing to remove");
	view.stdin.write("\t");
	await waitUntil(() => frame(view).includes("No hostnames in the local configuration for this tunnel."));
	expect(frame(view)).toContain("No hostnames in the local configuration for this tunnel.");
});

test("asks for a selected tunnel before offering hostname removal", async () => {
	const client: TuiOperations = {
		capabilities: async () => ({application_version: "0.19.1", operations: {}}),
		zoneCurrent: async () => ({default_zone: null}),
		zoneList: async () => ({default_zone: null, zones: []}),
		zoneUse: async zone => ({zone, persisted: true, directory_created: true}),
		hostnamePlan: async () => { throw new Error("not used"); },
		list: async () => ({scope_zone: null, listed_at: "2026-09-25T00:00:00Z", tunnels: []}),
		health: async () => ({scope_zone: null, checked_at: "2026-09-25T00:00:00Z", tunnels: []}),
	};
	const view = render(<App client={client}/>);
	await new Promise(resolve => setTimeout(resolve, 20));
	view.stdin.write("x");
	await waitUntil(() => frame(view).includes("Select a tunnel before removing a hostname"));
	expect(frame(view)).not.toContain("REMOVE HOSTNAME");
	expect(frame(view)).toContain("Select a tunnel before removing a hostname");
});

test("removes the active zone only after its exact name is typed", async () => {
	let inventoryLoads = 0;
	let plans = 0;
	const removed: string[] = [];
	const client: TuiOperations = {
		capabilities: async () => ({application_version: "0.19.1", operations: {}}),
		zoneCurrent: async () => ({default_zone: "example.com"}),
		zoneList: async () => ({default_zone: "example.com", zones: [{name: "example.com", is_default: true, tunnel_count: 1, route_count: 1, credential: {state: "ready", cert_present: true, cert_mode: "600", metadata_present: true, metadata_mode: "600"}}]}),
		zoneUse: async zone => ({zone, persisted: true, directory_created: true}),
		hostnamePlan: async () => { throw new Error("not used"); },
		zoneRemovePlan: async zone => {
			plans += 1;
			return {zone, zone_dir: "/home/user/.cloudflared/zones/example.com", tunnels: [{name: "api", uuid: "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa", unit: "cloudflared@example.com_api.service", yaml: "/home/user/.cloudflared/zones/example.com/api.yml", credential: "/home/user/.cloudflared/zones/example.com/aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa.json", routes: [{hostname: "api.example.com", service: "http://localhost:3000"}]}], files: {known: 4, other: 0, total: 4}, credential: {state: "ready"}, default_zone: {current: "example.com", will_clear: true}, dns: {mode: "manual", token_present: false, records: [{hostname: "api.example.com", content: "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa.cfargotunnel.com"}]}, privilege: {sudo_required: false}, warnings: ["CF_API_TOKEN is not available; DNS records must be removed manually"]};
		},
		list: async zone => { inventoryLoads += 1; return {scope_zone: zone ?? null, listed_at: "2026-09-25T00:00:00Z", tunnels: [{zone: "example.com", name: "api", uuid: "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa", unit: "cloudflared@example.com_api.service", status: "active", boot_state: "enabled", config: {yaml: {present: true, mode: "600"}, credential: {present: true, mode: "600"}, issues: []}, routes: [{hostname: "api.example.com", service: "http://localhost:3000"}]}]}; },
		health: async () => ({scope_zone: "example.com", checked_at: "2026-09-25T00:00:00Z", tunnels: []}),
	};
	const view = render(<App client={client} onRemoveZone={async zone => { removed.push(zone); }}/>);
	await waitUntil(() => inventoryLoads >= 2);
	view.stdin.write("D");
	await waitUntil(() => frame(view).includes("REMOVE ZONE · example.com"));
	expect(plans).toBe(1);
	expect(frame(view)).toContain("cloudflared@example.com_api.service");
	expect(frame(view)).toContain("api.example.com");
	expect(frame(view)).toContain("DNS: 1 record(s) must be removed manually.");
	expect(frame(view)).toContain("persisted default zone pointer will be cleared");
	expect(removed).toEqual([]);

	view.stdin.write("example");
	await waitUntil(() => frame(view).includes("confirm: example"));
	view.stdin.write("\r");
	await waitUntil(() => frame(view).includes("Type example.com exactly to confirm zone removal"));
	expect(removed).toEqual([]);
	expect(frame(view)).toContain("REMOVE ZONE · example.com");

	for (let i = 0; i < 7; i += 1) view.stdin.write("\u007F");
	view.stdin.write("example.com");
	await waitUntil(() => frame(view).includes("confirm: example.com▌"));
	view.stdin.write("\r");
	await waitUntil(() => removed.length === 1);
	expect(removed).toEqual(["example.com"]);
	expect(plans).toBe(1);
});

test("asks for an active Scope before offering zone removal", async () => {
	const client: TuiOperations = {
		capabilities: async () => ({application_version: "0.19.1", operations: {}}),
		zoneCurrent: async () => ({default_zone: null}),
		zoneList: async () => ({default_zone: null, zones: []}),
		zoneUse: async zone => ({zone, persisted: true, directory_created: true}),
		hostnamePlan: async () => { throw new Error("not used"); },
		zoneRemovePlan: async () => { throw new Error("must not be requested without a Scope"); },
		list: async () => ({scope_zone: null, listed_at: "2026-09-25T00:00:00Z", tunnels: []}),
		health: async () => ({scope_zone: null, checked_at: "2026-09-25T00:00:00Z", tunnels: []}),
	};
	const view = render(<App client={client}/>);
	await new Promise(resolve => setTimeout(resolve, 20));
	view.stdin.write("D");
	await waitUntil(() => frame(view).includes("Select a zone before removing it"));
	expect(frame(view)).toContain("Select a zone before removing it");
	expect(frame(view)).not.toContain("REMOVE ZONE");
});

test("cancels a pending zone removal plan without contacting the CLI again", async () => {
	let inventoryLoads = 0;
	let plans = 0;
	const removed: string[] = [];
	const client: TuiOperations = {
		capabilities: async () => ({application_version: "0.19.1", operations: {}}),
		zoneCurrent: async () => ({default_zone: "example.com"}),
		zoneList: async () => ({default_zone: "example.com", zones: [{name: "example.com", is_default: true, tunnel_count: 0, route_count: 0, credential: {state: "ready", cert_present: true, cert_mode: "600", metadata_present: true, metadata_mode: "600"}}]}),
		zoneUse: async zone => ({zone, persisted: true, directory_created: true}),
		hostnamePlan: async () => { throw new Error("not used"); },
		zoneRemovePlan: async zone => {
			plans += 1;
			return {zone, zone_dir: "/home/user/.cloudflared/zones/example.com", tunnels: [], files: {known: 2, other: 0, total: 2}, credential: {state: "ready"}, default_zone: {current: "example.com", will_clear: true}, dns: {mode: "manual", token_present: false, records: []}, privilege: {sudo_required: false}, warnings: []};
		},
		list: async zone => { inventoryLoads += 1; return {scope_zone: zone ?? null, listed_at: "2026-09-25T00:00:00Z", tunnels: []}; },
		health: async () => ({scope_zone: "example.com", checked_at: "2026-09-25T00:00:00Z", tunnels: []}),
	};
	const view = render(<App client={client} onRemoveZone={async zone => { removed.push(zone); }}/>);
	await waitUntil(() => inventoryLoads >= 2);
	view.stdin.write("D");
	await waitUntil(() => frame(view).includes("REMOVE ZONE · example.com"));
	view.stdin.write("\u001B");
	await waitUntil(() => !frame(view).includes("REMOVE ZONE · example.com"));
	expect(removed).toEqual([]);
	expect(plans).toBe(1);
});

test("surfaces user-service readiness warnings and user-systemd commands with zero sudo", async () => {
	let inventoryLoads = 0;
	const client: TuiOperations = {
		capabilities: async () => ({application_version: "0.20.0", service_manager: "user", privilege_escalation: false, operations: {}}),
		serviceCheck: async () => ({manager: "user", ready: false, reason: "linger_required", blockers: ["linger_required"], checked_at: "2026-10-10T12:00:00Z", checks: {user_manager: true, linger: false, template: true, launcher: true, cloudflared: true, hardening: true, journal: true, legacy_conflict: false}}),
		zoneCurrent: async () => ({default_zone: "example.com"}),
		zoneList: async () => ({default_zone: "example.com", zones: [{name: "example.com", is_default: true, tunnel_count: 1, route_count: 1, credential: {state: "ready", cert_present: true, cert_mode: "600", metadata_present: true, metadata_mode: "600"}}]}),
		zoneUse: async zone => ({zone, persisted: true, directory_created: true}),
		hostnamePlan: async () => { throw new Error("not used"); },
		list: async zone => { inventoryLoads += 1; return {scope_zone: zone ?? null, listed_at: "2026-09-25T00:00:00Z", tunnels: [{zone: "example.com", name: "api", uuid: "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa", unit: "cloudflared@example.com_api.service", manager: "user", status: "active", boot_state: "disabled", config: {yaml: {present: true, mode: "600"}, credential: {present: true, mode: "600"}, issues: []}, routes: [{hostname: "api.example.com", service: "http://localhost:3000"}]}]}; },
		health: async () => ({scope_zone: "example.com", checked_at: "2026-09-25T00:00:00Z", tunnels: []}),
	};
	const view = render(<App client={client}/>);
	await waitUntil(() => inventoryLoads >= 2 && frame(view).includes("linger_required"));
	expect(frame(view)).toContain("User systemd not ready (linger_required)");
	view.stdin.write("\t");
	await waitUntil(() => frame(view).includes("systemctl --user enable"));
	expect(frame(view)).toContain("systemctl --user enable cloudflared@example.com_api.service");
	expect(frame(view)).not.toContain("sudo systemctl");
});

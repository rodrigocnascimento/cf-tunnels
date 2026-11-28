export type JsonResponse<T> = {
	schema_version: number;
	operation: string;
	ok: true;
	data: T;
	warnings: string[];
};

export type Tunnel = {
	zone: string;
	name: string;
	uuid: string | null;
	unit: string;
	manager?: "user";
	status: "active" | "enabled" | "inactive" | "failed" | "unavailable" | "not-found" | "unknown";
	boot_state: string;
	config: {yaml: {present: boolean; mode: string | null}; credential: {present: boolean; mode: string | null}; issues: string[]};
	routes: Array<{hostname: string; service: string}>;
};

export type Inventory = {scope_zone: string | null; listed_at: string; tunnels: Tunnel[]};
export type ZoneContext = {default_zone: string | null};
export type Zone = {
	name: string;
	is_default: boolean;
	tunnel_count: number;
	route_count: number;
	credential: {state: "ready" | "missing" | "invalid"; cert_present: boolean; cert_mode: string | null; metadata_present: boolean; metadata_mode: string | null};
};
export type ZoneInventory = {default_zone: string | null; zones: Zone[]};
export type ZoneRemovalPlan = {
	zone: string;
	zone_dir: string;
	tunnels: Array<{
		name: string;
		uuid: string;
		unit: string;
		yaml: string;
		credential: string;
		routes: Array<{hostname: string; service: string}>;
	}>;
	files: {known: number; other: number; total: number};
	credential: {state: Zone["credential"]["state"]};
	default_zone: {current: string | null; will_clear: boolean};
	dns: {mode: "automatic" | "manual"; token_present: boolean; records: Array<{hostname: string; content: string}>};
	service_manager?: "user";
	privilege: {sudo_required: false};
	warnings: string[];
};
export type ZoneUse = {zone: string; persisted: true; directory_created: boolean};
export type ServicePrerequisites = {user_manager: boolean; linger: boolean; owned_template: boolean};
export type HostnamePlan = {
	zone: string | null;
	hostname: string;
	type: "http" | "ssh" | "tcp";
	service: string;
	tunnel_name: string;
	unit: string;
	yaml: string;
	existing_tunnel: boolean;
	existing_hostname: boolean;
	restart_required: boolean;
	origin_tls: {server_name: string | null; verify: boolean; configured: boolean};
	dns: {mode: "automatic"};
	service_manager?: "user";
	prerequisites?: ServicePrerequisites;
	privilege: {sudo_required: false};
};
export type HostnameRemovalPlan = {
	zone: string;
	hostname: string;
	tunnel_name: string;
	yaml: string;
	remaining_hostname_count: number;
	dns: {action: "unchanged"; reason: string};
	service_manager?: "user";
	prerequisites?: ServicePrerequisites;
	privilege: {sudo_required: false};
};
export type ServiceCheckData = {
	manager: "user";
	ready: boolean;
	reason: string;
	blockers: string[];
	checked_at: string;
	checks: {
		user_manager: boolean | null;
		linger: boolean | null;
		template: boolean | null;
		launcher: boolean | null;
		cloudflared: boolean | null;
		hardening: boolean | null;
		journal: boolean | null;
		legacy_conflict: boolean | null;
	};
};
export type ActivityLogEvent = {
	schema_version: 1;
	timestamp: string;
	type: "activity" | "cloudflare" | "systemd" | "journal" | "system";
	level: "debug" | "info" | "success" | "warning" | "error";
	message: string;
	context?: Record<string, unknown>;
};
export type Health = {
	scope_zone: string | null;
	checked_at: string;
	tunnels: Array<{
		zone: string;
		name: string;
		unit: string;
		config: {mode: string | null; uuid: string | null; credential: {present: boolean; mode: string | null}};
		systemd: {manager?: "user"; source: "systemd"; status: string; boot_state: string};
		routes: Array<{hostname: string; service: string; dns: {result: string | null; checked_at: string}}>
	}>;
};

export type CapabilityData = {application_version: string; service_manager?: "user"; privilege_escalation?: false; operations: Record<string, unknown>};

import * as fs from 'fs';
import * as path from 'path';

interface AllowlistFile {
    extension_ids?: unknown;
}

let cachedAllowlist: Set<string> | null | undefined = undefined;

/**
 * Evaluation filter is enabled when EVALUATION_FILTER is set to a truthy
 * value such as `paper` / `true` / `1`. Unset/off/false/no disables it.
 */
export function isEvaluationFilterEnabled(): boolean {
    const raw = (process.env.EVALUATION_FILTER ?? '').trim().toLowerCase();
    if (raw === '' || raw === '0' || raw === 'false' || raw === 'off' || raw === 'no') {
        return false;
    }
    return true;
}

export function getAllowlistPath(): string {
    return (
        process.env.EVALUATION_ALLOWLIST_FILE ||
        path.join(process.cwd(), 'migrator', 'evaluation', 'paper_extension_ids.json')
    );
}

/**
 * Load the evaluation extension allowlist. Returns null when the filter is
 * disabled. Throws if the filter is enabled but the allowlist file is missing
 * or invalid (fail closed rather than accidentally exposing all extensions).
 */
export function loadEvaluationAllowlist(forceReload: boolean = false): Set<string> | null {
    if (!forceReload && cachedAllowlist !== undefined) {
        return cachedAllowlist;
    }

    if (!isEvaluationFilterEnabled()) {
        cachedAllowlist = null;
        return null;
    }

    const filePath = getAllowlistPath();
    let parsed: AllowlistFile;
    try {
        parsed = JSON.parse(fs.readFileSync(filePath, 'utf-8')) as AllowlistFile;
    } catch (error) {
        const message = error instanceof Error ? error.message : String(error);
        throw new Error(
            `Evaluation filter is enabled but allowlist could not be loaded from ${filePath}: ${message}`
        );
    }

    const ids = Array.isArray(parsed.extension_ids)
        ? parsed.extension_ids.filter(
              (value): value is string => typeof value === 'string' && value.length > 0
          )
        : [];

    if (ids.length === 0) {
        throw new Error(`Evaluation allowlist ${filePath} has no valid extension_ids`);
    }

    cachedAllowlist = new Set(ids);
    return cachedAllowlist;
}

export function getAllowedExtensionIds(): string[] | null {
    const set = loadEvaluationAllowlist();
    return set ? Array.from(set) : null;
}

export function isExtensionAllowed(extensionId: string | null | undefined): boolean {
    const set = loadEvaluationAllowlist();
    if (!set) return true;
    return typeof extensionId === 'string' && set.has(extensionId);
}

export function resetEvaluationAllowlistCache(): void {
    cachedAllowlist = undefined;
}

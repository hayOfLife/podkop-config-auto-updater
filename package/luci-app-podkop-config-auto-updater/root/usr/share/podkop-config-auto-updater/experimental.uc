import { validateDnsServers } from 'dns';
import { automaticMember } from 'subscriptions';
import { normalize } from 'core';

const rules = ['main', 'notUnderSanctions'];
const sourceFields = ['type', 'label', 'url', 'update_interval', 'link'];
const memberFields = ['section', 'source', 'role', 'include', 'exclude', 'via'];

function asList(value) {
	return type(value) == 'string' ? [value] : value || [];
}

function filled(source) {
	if (source?.['.type'] != 'source') return false;
	if (source.type == 'subscription') return type(source.url) == 'string' && length(trim(source.url));
	if (source.type == 'links') return length(source.link || []);
	if (source.type == 'json') return length(trim(source.outbound_json || ''));
	return source.type == 'interface';
}

function supportsVersion(runtime, patch) {
	let version = runtime?.experimental;
	let parts = type(version) == 'string' ? match(version, /^v?([0-9]+)\.([0-9]+)\.([0-9]+)(-r[0-9]+)?$/) : null;
	return !runtime?.stable && parts && (int(parts[1]) > 0 ||
		int(parts[2]) > 8 || (int(parts[2]) == 8 && int(parts[3]) >= patch));
}

export function youtubeRule(current, runtime) {
	if (!supportsVersion(runtime, 25)) die('experimental_youtube_version_required');
	if (current.youtube) {
		if (current.youtube['.type'] != 'section') die('native_section_collision');
		return 'youtube';
	}

	let matches = filter(keys(current), name => {
		let section = current[name], lists = asList(section.community_lists);
		return index(rules, name) < 0 && section['.type'] == 'section' && lc(section.label || '') == 'youtube' &&
			length(lists) == 1 && lists[0] == 'youtube';
	});
	if (length(matches) > 1) die('native_section_collision');
	return matches[0] || 'youtube';
};

export function applyHappPreset(current, native, patches, runtime, ignored) {
	if (!supportsVersion(runtime, 21)) return 0;
	let effective = {};
	for (let name, values in current) effective[name] = { ...values };
	for (let name, values in native.patches)
		effective[name] = { ...(effective[name] || {}), ...values, '.type': native.types[name] };
	let count = 0;
	for (let name, source in effective) {
		let fieldName = native.source_fields?.[name] || name;
		if (source['.type'] != 'source' || source.type != 'subscription' || source.user_agent_preset == 'happ' ||
			index(ignored || [], 'sources.' + fieldName + '.user_agent_preset') >= 0 ||
			index(ignored || [], 'sources.' + name + '.user_agent_preset') >= 0) continue;
		if (!patches[name]) patches[name] = {};
		patches[name].user_agent_preset = 'happ';
		native.types[name] = 'source';
		count++;
	}
	return count;
};

export function attachLocalSources(current, native, patches, ignored) {
	if (length(native.replace_members || [])) die('auto_sources_replace_conflict');
	let effective = {};
	for (let name, values in current) effective[name] = { ...values };
	for (let name, values in patches)
		effective[name] = { ...(effective[name] || {}), ...values, '.type': native.types[name] || effective[name]?.['.type'] };
	let count = 0;
	for (let sourceName in sort(keys(effective))) {
		let source = effective[sourceName];
		if (source['.type'] != 'source' || index(['subscription', 'links'], source.type) < 0 || !filled(source)) continue;
		for (let rule in rules) {
			if (effective[rule]?.['.type'] != 'section' || index(ignored || [], 'membership.' + rule) >= 0) continue;
			let found = false;
			for (let name, member in effective) {
				if (member['.type'] == 'member' && member.source == sourceName && member.section == rule &&
					(member.role || 'server') == 'server') { found = true; break; }
			}
			if (found) continue;
			let prefix = rule == 'main' ? 'pca_auto_m' : 'pca_auto_n', name;
			for (let i = 0; i < 1024; i++) {
				let candidate = prefix + i;
				if (!exists(effective, candidate)) { name = candidate; break; }
			}
			if (!name) die('native_section_collision');
			let member = automaticMember(rule, sourceName);
			patches[name] = member;
			native.types[name] = 'member';
			push(native.member_names, name);
			effective[name] = { ...member, '.type': 'member' };
			count++;
		}
	}
	return count;
};

function safeName(name) {
	return type(name) == 'string' && match(name, /^[A-Za-z_][A-Za-z0-9_]{0,63}$/) &&
		index(['settings', 'main', 'notUnderSanctions', 'direct', 'block'], name) < 0;
}

function text(value, maximum) {
	if (type(value) != 'string' || length(value) > maximum || index(value, '\u0000') >= 0 || match(value, /[[:cntrl:]]/))
		die('invalid_native_option');
}

function words(value) {
	if (type(value) != 'array' || length(value) > 256) die('invalid_native_filter');
	let seen = {};
	for (let item in value) {
		text(item, 128);
		if (!length(trim(item)) || seen[item]) die('invalid_native_filter');
		seen[item] = true;
	}
}

function entries(input, fields, kind, managedRules) {
	if (type(input) != 'object' || length(keys(input)) > 128) die('invalid_native_sections');
	for (let name, values in input) {
		if (!safeName(name) || index(managedRules, name) >= 0 || type(values) != 'object' || !length(keys(values))) die('invalid_native_sections');
		for (let key, value in values) {
			if (index(fields, key) < 0) die('invalid_native_option');
			if (key == 'include' || key == 'exclude') words(value);
			else if (key == 'link') {
				if (type(value) != 'array' || !length(value) || length(value) > 4096) die('invalid_native_source');
				let seen = {};
				for (let url in value) {
					normalize('urltest_proxy_links', url);
					if (seen[url]) die('invalid_native_source');
					seen[url] = true;
				}
			}
			else text(value, key == 'url' ? 8192 : key == 'label' ? 64 : 128);
		}
		if (kind == 'source') {
			if (values.type == 'links') {
				if (!values.link || exists(values, 'url') || exists(values, 'update_interval')) die('invalid_native_source');
				continue;
			}
			if (values.type != 'subscription' || values.link || !match(values.url || '', /^https:\/\/[A-Za-z0-9.-]+(:[0-9]{1,5})?(\/[^[:space:]]*)?$/))
				die('invalid_native_source');
			if (exists(values, 'update_interval') && values.update_interval != 'auto' && !match(values.update_interval, /^[1-9][0-9]{0,5}[mhd]$/))
				die('invalid_native_source');
		}
		else if (index(managedRules, values.section) < 0 || !safeName(values.source) ||
			index(['server', 'fallback'], values.role) < 0 || (values.via && (!safeName(values.via) || values.via == values.source)))
			die('invalid_native_member');
	}
	return input;
}

export function validateNative(input) {
	let managedRules = exists(input, 'youtube') ? [...rules, 'youtube'] : rules;
	let sources = entries(input.sources, sourceFields, 'source', managedRules);
	let members = entries(input.members, memberFields, 'member', managedRules);
	if (exists(input, 'youtube') &&
		!length(filter(keys(members), name => members[name].section == 'youtube' && members[name].role == 'server'))) die('native_empty_membership');
	for (let name in keys(sources)) if (exists(members, name)) die('native_section_collision');
	let replace = exists(input, 'replace_members') ? input.replace_members : [];
	if (type(replace) != 'array' || length(replace) > 2) die('invalid_native_membership');
	let seen = {};
	for (let rule in replace) {
		if (index(rules, rule) < 0 || seen[rule] || !length(filter(keys(members), name => members[name].section == rule)))
			die('invalid_native_membership');
		seen[rule] = true;
	}
	let dns = exists(input, 'dns_servers') ? validateDnsServers(input.dns_servers) : null;
	for (let row in dns || [])
		if (exists(sources, row.name) || exists(members, row.name) || index(managedRules, row.name) >= 0) die('native_section_collision');
	return { sources, members, replace_members: replace, dns_servers: dns };
};

export function nativeFields(input) {
	let fields = [];
	for (let group in ['sources', 'members'])
		for (let name, values in input[group])
			for (let key in keys(values)) push(fields, group + '.' + name + '.' + key);
	for (let rule in input.replace_members || []) push(fields, 'membership.' + rule);
	if (exists(input, 'dns_servers')) push(fields, 'settings.dns_servers');
	return fields;
};

export function selectNative(native, ignored) {
	let result = { sources: {}, members: {}, replace_members: native.replace_members, original: native };
	result.dns_servers = index(ignored, 'settings.dns_servers') < 0 ? native.dns_servers : null;
	for (let group in ['sources', 'members']) {
		for (let name, values in native[group]) {
			result[group][name] = {};
			for (let key, value in values)
				if (index(ignored, group + '.' + name + '.' + key) < 0) result[group][name][key] = value;
		}
	}
	return result;
};

function equal(left, right) {
	return sprintf('%J', left) == sprintf('%J', right);
}

function sameOption(key, left, right) {
	if ((key == 'include' || key == 'exclude') && left == null && type(right) == 'array' && !length(right)) return true;
	return equal(left, right);
}

function remapMember(member, sources, youtube) {
	let result = { ...member };
	if (result.section == 'youtube') result.section = youtube;
	for (let key in ['source', 'via'])
		if (sources[result[key]]) result[key] = sources[result[key]];
	return result;
}

function reuseRows(native, current, youtube) {
	let original = native.original || native;
	let sourceNames = {}, memberNames = {}, used = {};
	for (let group in ['sources', 'members'])
		for (let name in keys(original[group])) used[name] = true;

	for (let name, source in original.sources) {
		let existing = current[name];
		if (existing && (existing['.type'] != 'source' || source.type != 'subscription' ||
			(existing.type == 'subscription' && existing.url == source.url))) continue;
		let matches = filter(keys(current), id => {
			let local = current[id];
			if (used[id] || local['.type'] != 'source' || local.type != source.type) return false;
			return source.type == 'subscription' ? local.url == source.url : equal(asList(local.link), source.link);
		});
		let id = sort(matches)[0];
		if (!id && !existing && !used.src1 && length(keys(original.sources)) == 1 && current.src1?.['.type'] == 'source' &&
			!length(filter(keys(current.src1), key => substr(key, 0, 1) != '.'))) id = 'src1';
		if (!id) continue;
		sourceNames[name] = id;
		used[id] = true;
	}

	for (let name, member in original.members) {
		if (current[name]) continue;
		let desired = remapMember(member, sourceNames, youtube);
		let matches = filter(keys(current), id => {
			let local = current[id];
			return !used[id] && local['.type'] == 'member' && local.section == desired.section &&
				local.source == desired.source && (local.role || 'server') == desired.role &&
				(local.via || '') == (desired.via || '');
		});
		let exact = filter(matches, id => {
			let local = current[id];
			return equal(sort([...asList(local.include)]), sort([...asList(desired.include)])) &&
				equal(sort([...asList(local.exclude)]), sort([...asList(desired.exclude)]));
		});
		let id = sort(exact)[0] || (length(matches) == 1 ? matches[0] : null);
		if (!id) continue;
		memberNames[name] = id;
		used[id] = true;
	}

	let remap = document => {
		let sources = {}, members = {};
		for (let name, row in document.sources) sources[sourceNames[name] || name] = row;
		for (let name, row in document.members) members[memberNames[name] || name] = remapMember(row, sourceNames, youtube);
		return { sources, members };
	};
	return { ...native, ...remap(native), original: remap(original), aliases: { sources: sourceNames, members: memberNames } };
}

export function mergeNative(native, current, allowDeletes, ignored, youtube) {
	if (current?.settings?.['.type'] != 'settings' || current.settings.config_version != '2') die('experimental_version_required');
	let managedRules = youtube ? [...rules, youtube] : rules;
	let sourceFields = {};
	if (youtube) {
		native = reuseRows(native, current, youtube);
		for (let name, id in native.aliases.sources) sourceFields[id] = name;
		ignored = map(ignored || [], field => {
			let parts = split(field, '.');
			if (native.aliases[parts[0]]?.[parts[1]]) parts[1] = native.aliases[parts[0]][parts[1]];
			return join('.', parts);
		});
	}
	let original = native.original || native;
	let patches = {}, types = {}, counts = { added: 0, removed: 0, pending: 0 }, removed = [];
	for (let group in ['sources', 'members']) {
		let expected = group == 'sources' ? 'source' : 'member';
		for (let name, values in native[group]) {
			let old = current[name] || {};
			if (old['.type'] && old['.type'] != expected) die('native_section_collision');
			if (expected == 'member' && old['.type'] == 'member' && index(managedRules, old.section) < 0) die('native_section_collision');
			let patch = {};
			for (let key, value in values) {
				if (key == 'link' && old.type == 'links') {
					let links = asList(old.link);
					value = [...links, ...filter(value, link => index(links, link) < 0)];
				}
				if (!sameOption(key, old[key], value)) { patch[key] = value; counts.added++; }
			}
			if (length(keys(patch))) { patches[name] = patch; types[name] = expected; }
		}
	}
	let effective = {};
	for (let name, values in current) effective[name] = { ...values };
	for (let name, patch in patches) effective[name] = { ...(effective[name] || {}), ...patch, '.type': types[name] };
	for (let rule in native.replace_members) {
		let declared = filter(keys(original.members), name => original.members[name].section == rule);
		for (let name, values in current) {
			if (values['.type'] != 'member' || values.section != rule || index(declared, name) >= 0) continue;
			if (index(ignored, 'membership.' + rule) >= 0) die('protected_option_required');
			if (!allowDeletes) die('native_membership_delete_disabled');
			push(removed, name);
			delete effective[name];
			counts.removed++;
		}
		// Защищённое поле не должно подменить новый состав серверов при удалении прежних строк
		for (let name in declared) {
			for (let key, value in original.members[name])
				if (index(ignored, 'members.' + name + '.' + key) >= 0 && !sameOption(key, current[name]?.[key], value)) die('protected_option_required');
			for (let sourceName in [original.members[name].source, original.members[name].via]) {
				if (!sourceName || !original.sources[sourceName]) continue;
				for (let key, value in original.sources[sourceName])
					if (index(ignored, 'sources.' + sourceName + '.' + key) >= 0 && !equal(current[sourceName]?.[key], value)) die('protected_option_required');
			}
		}
	}
	let routable = {};
	for (let name, values in effective) {
		if (values['.type'] != 'member' || index(managedRules, values.section) < 0) continue;
		if (!exists(original.members, name) && index(native.replace_members, values.section) < 0) continue;
		if (!filled(effective[values.source]) || (values.via && (!filled(effective[values.via]) || values.via == values.source)))
			die('invalid_native_reference');
		if (index(['server', 'fallback'], values.role || 'server') < 0) die('invalid_native_member');
		routable[values.section] = true;
	}
	for (let name, values in original.members)
		if (!effective[name] || effective[name]['.type'] != 'member' || effective[name].section != values.section) die('protected_option_required');
	for (let rule in native.replace_members) if (!routable[rule]) die('native_empty_membership');
	return { patches, types, delete_sections: removed, replace_members: native.replace_members,
		member_names: keys(original.members), rule_names: managedRules, source_fields: sourceFields,
		members: original.members, counts, routable };
};

export function validateNativeCursor(staged, native) {
	if (staged.get('podkop', 'settings') != 'settings' || staged.get('podkop', 'settings', 'config_version') != '2')
		die('experimental_version_required');
	for (let name in native.member_names || []) {
		let member = staged.get_all('podkop', name);
		if (member?.['.type'] != 'member' || index(native.rule_names || rules, member.section) < 0 || staged.get('podkop', member.section) != 'section' ||
			!filled(staged.get_all('podkop', member.source)) ||
			(member.via && (!filled(staged.get_all('podkop', member.via)) || member.via == member.source)))
			die('invalid_native_reference');
	}
	let route = staged.get('podkop', 'settings', 'download_lists_via_proxy_section');
	if (staged.get('podkop', 'settings', 'download_lists_via_proxy') != '1') return;
	if (!route || staged.get('podkop', route) != 'section') die('invalid_proxy_section');
	let valid = false;
	staged.foreach('podkop', 'member', member => {
		if (member.section != route) return;
		let source = staged.get_all('podkop', member.source);
		if (filled(source)) valid = true;
	});
	if (!valid) die('invalid_proxy_section');
};

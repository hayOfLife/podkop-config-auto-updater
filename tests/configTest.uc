import { parseConfig, validateConfig, selectConfig, configFields, mergeConfig } from 'config';
import { readfile } from 'fs';
let passed = 0;
function check(value, label) { if (!value) die(label); passed++; }
function rejects(fn, label) { let failed = false; try { fn(); } catch (e) { failed = true; } check(failed, label); }
function rejectsCode(fn, code, label) { let actual = ''; try { fn(); } catch (e) { actual = split(e.message || '', '\n')[0]; } check(actual == code, label); }
check(parseConfig('// Заголовок\n{"x": [/* Группа */1, 2]} // Конец').x[1] == 2, 'line and block comments including EOF');
check(parseConfig('{"url":"https://example.com/a/*b*/", "text":"// keep"}').text == '// keep', 'preserve comment markers inside strings');
let escaped = { text: 'quote " slash \\ // /* */', url: 'vless://demo@example.com' };
check(parseConfig(sprintf('%J', escaped)).text == escaped.text, 'preserve escaped quotes and backslashes');
check(parseConfig('{// heading\r"x":1}').x == 1, 'CR line ending');
rejects(() => parseConfig('{"x":1/* unfinished}'), 'reject unfinished block comment');
rejects(() => parseConfig('{"x":1/* gap */2}'), 'comments must not concatenate number tokens');
rejects(() => parseConfig('{"x":tr/* gap */ue}'), 'comments must not concatenate literal tokens');
check(parseConfig('{"x":[1,]}').x[0] == 1, 'preserve native parser trailing comma compatibility');
rejects(() => parseConfig('{"x":"unterminated // text}'), 'unterminated string remains invalid');
let input = { schema_version: 2, revision: 'extended-1', main: {
	urltest_check_interval: '5m', future_option: 'value', community_lists: ['telegram', 'google_play'],
	user_domains: ['example.com']
}, settings: { dns_type: 'doh', dns_server: 'dns.example.com/dns-query', bootstrap_dns_server: '192.0.2.1',
	download_lists_via_proxy: '1', update_interval: '3h', download_lists_via_proxy_section: 'main' } };
let feed = validateConfig(input);
let result = mergeConfig({ community_lists: ['russia_inside'], user_domain_list_type: 'text' }, { dns_server: '192.0.2.5' }, feed, true);
check(result.patches.main.future_option == 'value', 'accept future MAIN options');
check(length(result.patches.main.community_lists) == 3, 'append generic UCI lists');
check(result.patches.settings.dns_type == 'doh' && result.patches.settings.dns_server == 'dns.example.com/dns-query', 'explicit DNS settings');
check(result.patches.main.user_domains_text == 'example.com', 'preserve domain merge contract');
let repeated = mergeConfig(result.patches.main, result.patches.settings, feed, true);
check(!length(keys(repeated.patches.main)) && !length(keys(repeated.patches.settings)), 'extended configuration idempotent');
rejects(() => validateConfig({ ...input, settings: { arbitrary_global: 'value' } }), 'reject unrelated global setting');
rejects(() => validateConfig({ ...input, main: { '.type': 'settings' } }), 'reject UCI metadata key');
rejects(() => validateConfig({ ...input, main: { 'valid\ninjected': 'value' } }), 'reject newline in option name');
rejects(() => validateConfig({ ...input, revision: 'good\ninjected' }), 'reject newline in revision');
rejects(() => validateConfig({ ...input, settings: { dns_server: 'example.com\ninjected' } }), 'reject newline in DNS');
rejects(() => validateConfig({ ...input, main: { user_domains: [], user_domains_text: 'example.com' } }), 'reject ambiguous representations');
rejects(() => validateConfig({ ...input, settings: { dns_type: 'invalid' } }), 'reject unknown DNS protocol');
rejects(() => validateConfig({ ...input, settings: { download_lists_via_proxy: true } }), 'UCI flags must be explicit strings');
let deletion = validateConfig({ schema_version: 2, revision: 'delete-1', main: {
	future_option: { value: 'old', delete: true }, community_lists: [{ value: 'telegram', delete: true }]
}, settings: {} });
let deleted = mergeConfig({ future_option: 'old', community_lists: ['telegram', 'google_play'] }, {}, deletion, true);
check(exists(deleted.patches.main, 'future_option') && deleted.patches.main.future_option == null, 'exact scalar delete');
check(join(',', deleted.patches.main.community_lists) == 'google_play', 'generic list delete');
check(!length(keys(mergeConfig({ future_option: 'new' }, {}, deletion, true).patches.main)), 'keep changed scalar on deletion mismatch');
check(!length(keys(mergeConfig({ future_option: 'old' }, {}, deletion, false).patches.main)), 'respect deletion switch for all options');
let example = validateConfig(json(readfile('examples/main.json')));
let demo = mergeConfig({}, {}, example, true);
check(length(demo.patches.main.urltest_proxy_links) == 1, 'synthetic example produces one demonstration proxy');
check(demo.patches.settings.dns_type == 'doh', 'synthetic example settings use supported format');
let ignored = ['main.user_domains', 'settings.dns_server', 'main.future_option'];
let chosen = selectConfig(input, ignored);
let limited = mergeConfig({}, { dns_server: '192.0.2.8' }, chosen, true, ignored);
check(!exists(limited.patches.main, 'user_domains_text') && !exists(limited.patches.settings, 'dns_server'), 'disabled lists and scalar do not apply');
check(!exists(limited.patches.main, 'future_option') && limited.patches.settings.dns_type == 'doh', 'independent fields continue applying');
check(index(configFields(input), 'main.future_option') >= 0, 'discover future fields without values');
let textInput = { schema_version: 2, revision: 'text-1', main: { user_domains_text: 'example.com' }, settings: {} };
check(!length(selectConfig(textInput, ['main.user_domains']).sections.main.lists.user_domains), 'list checkbox covers text alias');
check(configFields(textInput)[0] == 'main.user_domains', 'text alias displayed as one checkbox');
let ignoredDelete = selectConfig({ schema_version: 2, revision: 'delete-2', main: {
	user_domains: [{value: 'example.com', delete: true}] }, settings: {} }, ['main.user_domains']);
let preserved = mergeConfig({ user_domain_list_type: 'text', user_domains_text: 'example.com' }, {}, ignoredDelete, true, ['main.user_domains']);
check(!length(keys(preserved.patches.main)), 'disabled field also skips deletion');
let required = selectConfig(textInput, ['main.user_domain_list_type']);
rejects(() => mergeConfig({user_domain_list_type: 'disabled'}, {}, required, true, ['main.user_domain_list_type']), 'cannot implicitly enable protected list');
check(mergeConfig({user_domain_list_type: 'text'}, {}, required, true, ['main.user_domain_list_type']).patches.main.user_domains_text == 'example.com', 'existing enabled list can be filled without changing its protected type');
rejects(() => selectConfig({...input, settings: {dns_type: 'invalid'}}, ['settings.dns_type']), 'disabled fields still undergo validation');
rejects(() => selectConfig(input, ['settings.dns_server\ninjected']), 'invalid local selector rejected');
let legacy = { schema_version: 1, section: 'main', revision: 'legacy', urltest_proxy_links: [], user_domains: ['example.com'], user_subnets: [] };
check(!length(selectConfig(legacy, ['main.user_domains']).sections.main.lists.user_domains), 'legacy feeds respect local selection');

let splitInput = { schema_version: 3, revision: 'split-1', main: {
	user_domains: ['ordinary.example', { value: 'ai.example', delete: true }],
	community_lists: ['telegram', { value: 'google_ai', delete: true }]
}, notUnderSanctions: {
	connection_type: 'proxy', proxy_config_type: 'urltest', urltest_proxy_links: ['vless://second@example.com:443'],
	user_domains: [{ comment: 'AI services' }, 'ai.example'], community_lists: ['google_ai']
}, settings: {} };
let oldMain = { user_domain_list_type: 'text', user_domains_text: '// My devices\nmanual.example\nai.example', community_lists: ['google_ai'] };
let splitFeed = selectConfig(splitInput, []);
let splitResult = mergeConfig(oldMain, {}, splitFeed, true);
check(splitResult.patches.main.user_domains_text == '// My devices\nmanual.example\nordinary.example', 'move keeps unrelated manual values and comments');
check(splitResult.patches.notUnderSanctions.user_domains_text == '// AI services\nai.example', 'group title reaches Podkop text');
check(join(',', splitResult.patches.notUnderSanctions.community_lists) == 'google_ai', 'second section community lists');
check(join(',', splitResult.order) == 'notUnderSanctions,main', 'schema3 requires regional section priority');
check(index(configFields(splitInput), 'notUnderSanctions.user_domains') >= 0, 'second section checkboxes discovered');
let splitAgain = mergeConfig({ ...oldMain, ...splitResult.patches.main }, {}, splitFeed, true, [], splitResult.patches.notUnderSanctions);
check(!length(keys(splitAgain.patches.main)) && !length(keys(splitAgain.patches.notUnderSanctions)), 'two section merge and comments idempotent');
rejects(() => mergeConfig(oldMain, {}, splitFeed, false), 'cannot partly migrate with deletes disabled');
rejects(() => mergeConfig(oldMain, {}, selectConfig(splitInput, ['notUnderSanctions.user_domains']), true, ['notUnderSanctions.user_domains']), 'cannot delete source while target checkbox is disabled');
rejects(() => mergeConfig(oldMain, {}, selectConfig(splitInput, ['main.user_domains']), true, ['main.user_domains']), 'cannot leave source while migrating target');
let switchedOff = ['main.user_domains', 'notUnderSanctions.user_domains'];
rejects(() => mergeConfig(oldMain, {}, selectConfig(splitInput, switchedOff), true, switchedOff), 'both disabled fields keep migration atomic');
let cleanMain = { user_domain_list_type: 'text', user_domains_text: 'manual.example', community_lists: [] };
check(mergeConfig(cleanMain, {}, splitFeed, false).patches.notUnderSanctions.user_domains_text == '// AI services\nai.example', 'fresh router does not require unrelated deletion permission');
rejects(() => validateConfig({ ...splitInput, anotherSection: {} }), 'unapproved third section rejected');
rejects(() => validateConfig({ ...splitInput, notUnderSanctions: null }), 'schema3 requires explicit second section');
rejects(() => validateConfig({ ...input, main: { user_domains: [{ comment: 'heading' }, 'example.com'] } }), 'old schema does not accept new comment entries');
rejects(() => validateConfig({ ...splitInput, main: { urltest_proxy_links: [{ comment: 'heading' }] } }), 'comments forbidden in proxies');
rejects(() => validateConfig({ ...splitInput, main: { user_domains: [{ comment: 'line\ninjection' }] } }), 'multiline title rejected');
rejects(() => validateConfig({ ...splitInput, main: { user_domains: [{ comment: 'title\u0000hidden' }] } }), 'NUL title rejected explicitly');
rejects(() => validateConfig({ ...splitInput, main: { user_domains: [{ comment: 'heading', value: 'example.com' }] } }), 'ambiguous title entry rejected');
let textAliases = { ...splitInput, main: {}, notUnderSanctions: { user_domains_text: 'ai.example' } };
check(configFields(textAliases)[0] == 'notUnderSanctions.user_domains', 'second section text alias canonical');
check(!length(selectConfig(textAliases, ['notUnderSanctions.user_domains']).sections.notUnderSanctions.lists.user_domains), 'second section text alias filter');
let headers = validateConfig({ ...splitInput, main: {}, notUnderSanctions: {
	user_domains: [{ comment: 'AI' }, 'ai.example', { value: 'remove.example', delete: true }], user_domain_list_type: 'text'
} });
let dynamic = { user_domain_list_type: 'dynamic', user_domains: ['local.example', 'remove.example'], user_domains_text: '// Local\nhidden.example' };
let converted = mergeConfig({}, {}, headers, true, [], dynamic);
check(converted.patches.notUnderSanctions.user_domain_list_type == 'text' &&
	converted.patches.notUnderSanctions.user_domains_text == '// Local\nhidden.example\nlocal.example\n// AI\nai.example', 'explicit dynamic to text preserves active and hidden manual data');
check(join(',', converted.patches.notUnderSanctions.user_domains) == 'local.example', 'conversion removes deleted entry from hidden dynamic representation');
check(converted.counts['notUnderSanctions.user_domains'].removed == 1, 'conversion counts physical removals once');
let noType = selectConfig({ ...splitInput, main: {}, notUnderSanctions: { user_domains: [{ comment: 'AI' }, 'ai.example'] } }, []);
rejects(() => mergeConfig({}, {}, noType, true, [], dynamic), 'comments do not silently convert dynamic lists');
let protectedType = selectConfig({ ...splitInput, main: {}, notUnderSanctions: { user_domains: [{ comment: 'AI' }, 'ai.example'], user_domain_list_type: 'text' } }, ['notUnderSanctions.user_domain_list_type']);
rejects(() => mergeConfig({}, {}, protectedType, true, ['notUnderSanctions.user_domain_list_type'], dynamic), 'disabled type checkbox cannot be bypassed by comment conversion');
let noPool = validateConfig({ ...splitInput, main: {}, notUnderSanctions: { connection_type: 'proxy', proxy_config_type: 'urltest' } });
rejects(() => mergeConfig({}, {}, noPool, true), 'empty second URLTest rejected after scalar settings');
let gone = validateConfig({ ...splitInput, main: {}, notUnderSanctions: { user_domains: [{ comment: 'AI' }, { value: 'ai.example', delete: true }] } });
let cleared = mergeConfig({}, {}, gone, true, [], { user_domain_list_type: 'text', user_domains_text: '// AI\nai.example' });
check(cleared.patches.notUnderSanctions.user_domains_text == '', 'never write comments-only text fields');
let noProxyOptions = ['notUnderSanctions.connection_type', 'notUnderSanctions.proxy_config_type', 'notUnderSanctions.urltest_proxy_links'];
rejects(() => mergeConfig(oldMain, {}, selectConfig(splitInput, noProxyOptions), true, noProxyOptions), 'migration cannot remove source while target proxy options are disabled');
let inactive = { ...splitInput, notUnderSanctions: { ...splitInput.notUnderSanctions, user_domains: ['ai.example'], user_domain_list_type: 'disabled' } };
rejects(() => mergeConfig(oldMain, {}, validateConfig(inactive), true), 'migration cannot move rules into disabled target list');
let standaloneTitle = validateConfig({ ...splitInput, main: {}, notUnderSanctions: { user_domains: [{ comment: 'No values' }] } });
check(!length(keys(mergeConfig({}, {}, standaloneTitle, true).patches.notUnderSanctions)), 'heading without addresses does not create a section');
let spacedTitle = validateConfig({ ...splitInput, main: {}, notUnderSanctions: { user_domains: [{ comment: ' AI  ' }, 'ai.example'] } });
let spacedFirst = mergeConfig({}, {}, spacedTitle, true);
check(!length(keys(mergeConfig({}, {}, spacedTitle, true, [], spacedFirst.patches.notUnderSanctions).patches.notUnderSanctions)), 'title whitespace does not accumulate duplicate headers');
for (let name in ['main', 'notUnderSanctions']) {
	let typeOnly = { schema_version: 3, revision: 'protected-conversion', main: {}, notUnderSanctions: {}, settings: {} };
	typeOnly[name] = { user_domain_list_type: 'text', user_subnet_list_type: 'text' };
	let old = { ...dynamic, user_subnet_list_type: 'dynamic', user_subnets: ['192.0.2.0/24'], user_subnets_text: '198.51.100.0/24' };
	for (let field in ['user_domains', 'user_subnets']) {
		let blocked = [name + '.' + field];
		let filtered = selectConfig(typeOnly, blocked);
		rejectsCode(() => mergeConfig(name == 'main' ? old : {}, {}, filtered, true, blocked, name == 'main' ? {} : old),
			'protected_option_required', 'implicit text alias cannot bypass ' + name + '.' + field);
	}
}
let activeProxy = 'vless://active@example.test:443';
let oldUrl = { connection_type: 'proxy', proxy_config_type: 'url', proxy_string: activeProxy, urltest_proxy_links: ['vless://hidden@example.test:443'] };
let targetPool = { connection_type: 'proxy', proxy_config_type: 'urltest', urltest_proxy_links: ['vless://target@example.test:443'] };
let proxyMove = { schema_version: 3, revision: 'move-active-url', main: { urltest_proxy_links: [{ value: activeProxy, delete: true }] },
	notUnderSanctions: { urltest_proxy_links: [activeProxy] }, settings: {} };
let blockedProxy = ['notUnderSanctions.urltest_proxy_links'];
rejectsCode(() => mergeConfig(oldUrl, {}, selectConfig(proxyMove, blockedProxy), true, blockedProxy, targetPool),
	'section_move_blocked', 'active URL cannot be deleted while target proxy list is disabled');
rejectsCode(() => mergeConfig(oldUrl, {}, selectConfig(proxyMove, []), false, [], targetPool),
	'section_move_blocked', 'active URL move requires deletion permission');

let nativeInput = { schema_version: 4, revision: 'native-subscriptions', main: {
	user_domains: ['ordinary.example', { value: 'ai.example', delete: true }]
}, notUnderSanctions: { enabled: '1', user_domain_list_type: 'text', user_domains: [{ comment: 'AI' }, 'ai.example'] },
	settings: { urltest_check_interval: '3m', urltest_tolerance: '50', urltest_testing_url: 'https://check.example/204' },
	sources: { provider: { type: 'subscription', label: 'Example provider', url: 'https://provider.example/sub', update_interval: '1d' } },
	members: {
		main_provider: { section: 'main', source: 'provider', role: 'server', include: [], exclude: ['ОБХОД'] },
		nas_provider: { section: 'notUnderSanctions', source: 'provider', role: 'server', include: ['Germany'], exclude: ['ОБХОД'] }
	}, replace_members: ['main', 'notUnderSanctions'] };
let nativeCurrent = {
	settings: { '.type': 'settings', config_version: '2' },
	main: { '.type': 'section', user_domain_list_type: 'text', user_domains_text: 'ai.example' },
	notUnderSanctions: { '.type': 'section' },
	old_source: { '.type': 'source', type: 'subscription', url: 'https://old.example/sub' },
	old_main: { '.type': 'member', section: 'main', source: 'old_source', role: 'server' },
	unrelated: { '.type': 'member', section: 'other', source: 'old_source', role: 'server' }
};
let nativeFeed = selectConfig(nativeInput, []);
let youtubeMember = { section: 'youtube', source: 'provider', role: 'server', include: ['🇳🇱'], exclude: ['Обход', 'LTE'] };
let youtubeFallback = { section: 'youtube', source: 'provider', role: 'fallback', include: [], exclude: ['🇳🇱', 'Обход', 'LTE'] };
let youtubeInput = { ...nativeInput, replace_members: [], youtube: { label: 'YouTube', enabled: '1', community_lists: ['youtube'] },
	members: { ...nativeInput.members, youtube_provider: youtubeMember, youtube_fallback: youtubeFallback } };
let youtubeFeed = selectConfig(youtubeInput, []);
let youtubeCurrent = { ...nativeCurrent,
	src1: { '.type': 'source', ...youtubeInput.sources.provider },
	rule1: { '.type': 'section', ...youtubeInput.youtube },
	local_main: { '.type': 'member', section: 'main', source: 'src1', role: 'server' },
	local_youtube: { '.type': 'member', ...youtubeMember, section: 'rule1', source: 'src1' },
	local_fallback: { '.type': 'member', ...youtubeFallback, section: 'rule1', source: 'src1' } };
let latest = { experimental: '0.8.25-r1' };
let youtubePatches = mergeConfig(youtubeCurrent.main, youtubeCurrent.settings, youtubeFeed, true, [],
	youtubeCurrent.notUnderSanctions, youtubeCurrent, latest);
check(join(',', youtubePatches.order) == 'rule1,notUnderSanctions,main', 'existing YouTube rule keeps its ID and takes precedence');
check(!exists(youtubePatches.patches, 'provider') && youtubePatches.patches.nas_provider.source == 'src1',
	'existing subscription with the same URL is reused');
check(!exists(youtubePatches.patches, 'youtube_provider') && !exists(youtubePatches.patches, 'youtube_fallback') &&
	!exists(youtubePatches.patches, 'main_provider') && youtubePatches.patches.local_main.exclude[0] == 'ОБХОД',
	'existing roles are reused and their feed filters are applied');
check(!length(youtubePatches.native.delete_sections), 'adoption preserves unrelated sources and members');
let occupiedName = { ...youtubeCurrent, provider: youtubeCurrent.old_source };
let adoptedAlias = mergeConfig(occupiedName.main, occupiedName.settings, youtubeFeed, true, [],
	occupiedName.notUnderSanctions, occupiedName, latest);
check(!exists(adoptedAlias.patches, 'provider') && adoptedAlias.patches.nas_provider.source == 'src1',
	'matching subscription URL wins over an existing different source at the requested ID');
rejects(() => mergeConfig(youtubeCurrent.main, youtubeCurrent.settings, youtubeFeed, true, [],
	youtubeCurrent.notUnderSanctions, youtubeCurrent, { experimental: '0.8.24-r1' }), 'YouTube feed requires Experimental 0.8.25');

let youtubeCheck = 'https://video.example/generate_204';
let localCheck = 'https://video.example/status';
let checkInput = { ...youtubeInput, youtube: { ...youtubeInput.youtube, check_url: [youtubeCheck] } };
function mergeYoutubeChecks(input, old, ignored, allowDeletes) {
	let state = { ...youtubeCurrent, main: { ...youtubeCurrent.main, user_domains_text: '' },
		rule1: { ...youtubeCurrent.rule1, check_url: old } };
	return mergeConfig(state.main, state.settings, selectConfig(input, ignored), allowDeletes, ignored,
		state.notUnderSanctions, state, latest).patches.rule1;
}
check(join(',', mergeYoutubeChecks(checkInput, localCheck, [], true).check_url) == localCheck + ',' + youtubeCheck,
	'add a check URL to the existing YouTube rule and preserve its previous check URL');
check(!exists(mergeYoutubeChecks(checkInput, [localCheck, youtubeCheck], [], true), 'check_url'),
	'repeat application does not duplicate the check URL');
check(!exists(mergeYoutubeChecks(checkInput, [localCheck], ['youtube.check_url'], true), 'check_url'),
	'disabling YouTube check URLs preserves the local list');
let removeCheck = { ...youtubeInput, youtube: { ...youtubeInput.youtube, check_url: [{ value: youtubeCheck, delete: true }] } };
check(join(',', mergeYoutubeChecks(removeCheck, [localCheck, youtubeCheck], [], true).check_url) == localCheck &&
	!exists(mergeYoutubeChecks(removeCheck, [localCheck, youtubeCheck], [], false), 'check_url'),
	'delete a YouTube check URL only when deletions are enabled');
check(index(configFields(checkInput), 'youtube.check_url') >= 0, 'expose the YouTube check URL list as one option');
rejectsCode(() => selectConfig({ ...youtubeInput, youtube: { ...youtubeInput.youtube, check_url: youtubeCheck } }, []),
	'invalid_native_rule', 'YouTube check URL must be a list');
rejectsCode(() => selectConfig({ ...youtubeInput, youtube: { ...youtubeInput.youtube, check_url: ['https:///path'] } }, ['youtube.check_url']),
	'invalid_setting', 'reject a check URL missing its host even when the option is ignored');

let stock = { settings: nativeCurrent.settings, main: nativeCurrent.main,
	src1: { '.type': 'source' }, stock_main: { '.type': 'member', section: 'main', source: 'src1', role: 'server' } };
let onStock = mergeConfig(stock.main, stock.settings, youtubeFeed, true, [], {}, stock, latest);
check(onStock.patches.src1.type == 'subscription' && onStock.patches.youtube_provider.source == 'src1' &&
	onStock.patches.youtube_fallback.role == 'fallback' && onStock.patches.youtube.community_lists[0] == 'youtube',
	'empty stock source is populated as a native subscription and both YouTube rows point to it');
let linksFeed = selectConfig({ ...youtubeInput,
	sources: { provider: { type: 'links', link: ['vless://test@example.test:443'] } } }, []);
let onLinks = mergeConfig(stock.main, stock.settings, linksFeed, true, [], {}, stock, latest);
check(onLinks.patches.src1.type == 'links' && onLinks.patches.src1.link[0] == 'vless://test@example.test:443',
	'direct server links are supported when the source has no subscription');
let storedLinks = { ...stock, provider: { '.type': 'source', type: 'links', link: ['vless://local@example.test:443'] } };
let mergedLinks = mergeConfig(storedLinks.main, storedLinks.settings, linksFeed, true, [], {}, storedLinks, latest);
check(join(',', mergedLinks.patches.provider.link) == 'vless://local@example.test:443,vless://test@example.test:443',
	'direct server links are added to the existing list');
rejects(() => selectConfig({ ...youtubeInput,
	sources: { provider: { ...youtubeInput.sources.provider, link: ['vless://test@example.test:443'] } } }, []),
	'a source cannot mix a native subscription with direct links');

let nativeResult = mergeConfig(nativeCurrent.main, nativeCurrent.settings, nativeFeed, true, [], nativeCurrent.notUnderSanctions, nativeCurrent);
check(nativeResult.native.types.provider == 'source' && nativeResult.native.types.main_provider == 'member', 'native sources and members have explicit UCI types');
check(join(',', nativeResult.native.delete_sections) == 'old_main', 'replace only old members of declared rules');
check(!exists(nativeResult.patches, 'old_source') && !exists(nativeResult.patches, 'unrelated'), 'native replacement preserves unrelated sources and members');
check(nativeResult.patches.settings.urltest_check_interval == '3m' && !exists(nativeResult.patches.main, 'urltest_proxy_links'), 'native checks global and subscription-only rules have no proxies');
check(nativeResult.patches.notUnderSanctions.user_domains_text == '// AI\nai.example', 'native route move supported by membership instead of old proxy links');
let nativeAgain = {};
for (let name, values in nativeCurrent) nativeAgain[name] = { ...values };
for (let name in nativeResult.native.delete_sections) delete nativeAgain[name];
for (let name, patch in nativeResult.patches) nativeAgain[name] = { ...(nativeAgain[name] || {}), ...patch, '.type': nativeResult.native.types[name] || (name == 'settings' ? 'settings' : 'section') };
let sameNative = mergeConfig(nativeAgain.main, nativeAgain.settings, nativeFeed, true, [], nativeAgain.notUnderSanctions, nativeAgain);
check(!length(filter(keys(sameNative.patches), name => length(keys(sameNative.patches[name])))) && !length(sameNative.native.delete_sections), 'native subscriptions and membership replacement idempotent');
check(index(configFields(nativeInput), 'sources.provider.url') >= 0 && index(configFields(nativeInput), 'members.nas_provider.include') >= 0 && index(configFields(nativeInput), 'membership.main') >= 0, 'native field discovery has individual options and replacement controls');
rejectsCode(() => mergeConfig({}, {}, nativeFeed, true, [], {}, {}), 'experimental_version_required', 'native schema cannot migrate stable or old experimental configuration');
rejectsCode(() => mergeConfig(nativeCurrent.main, nativeCurrent.settings, nativeFeed, false, [], {}, nativeCurrent), 'native_membership_delete_disabled', 'membership replacement requires deletes for existing old rows');
let blockedMembership = ['membership.main'];
rejectsCode(() => mergeConfig(nativeCurrent.main, nativeCurrent.settings, selectConfig(nativeInput, blockedMembership), true, blockedMembership, {}, nativeCurrent), 'protected_option_required', 'protected membership prevents partial replacement');
for (let blockedField in ['sources.provider.url', 'members.nas_provider.include', 'members.main_provider.source']) {
	let blocked = [blockedField];
	rejectsCode(() => mergeConfig(nativeCurrent.main, nativeCurrent.settings, selectConfig(nativeInput, blocked), true, blocked, {}, nativeCurrent), 'protected_option_required', 'protected native option prevents replacement: ' + blockedField);
}
let collidedNative = { ...nativeCurrent, provider: { '.type': 'section' } };
rejectsCode(() => mergeConfig({}, nativeCurrent.settings, nativeFeed, true, [], {}, collidedNative), 'native_section_collision', 'native source cannot overwrite another UCI type');
rejects(() => validateConfig({ ...nativeInput, main: { urltest_proxy_links: ['vless://old@example.test:443'] } }), 'native schema rejects obsolete proxy fields');
rejects(() => validateConfig({ ...nativeInput, settings: { config_version: '1' } }), 'native file cannot downgrade config version');
rejects(() => validateConfig({ ...nativeInput, sources: { provider: { type: 'subscription', url: 'http://provider.example/sub' } } }), 'subscriptions require HTTPS');
rejects(() => validateConfig({ ...nativeInput, sources: { 'provider;touch': nativeInput.sources.provider } }), 'native section ids cannot inject UCI names');
rejects(() => validateConfig({ ...nativeInput, members: { nas_provider: { ...nativeInput.members.nas_provider, include: ['Germany\ninjected'] } } }), 'native filter rejects control characters');
rejects(() => validateConfig({ ...nativeInput, replace_members: ['main', 'main'] }), 'native replacement cannot duplicate a rule');
rejects(() => validateConfig({ ...nativeInput, replace_members: '' }), 'native replacement requires an array');
let missingReference = { ...nativeInput, members: { ...nativeInput.members, nas_provider: { ...nativeInput.members.nas_provider, source: 'unknown_source' } } };
rejectsCode(() => mergeConfig(nativeCurrent.main, nativeCurrent.settings, selectConfig(missingReference, []), true, [], {}, nativeCurrent), 'invalid_native_reference', 'native members require an effective filled source');
let nativeChangedFilter = { ...nativeInput, members: { ...nativeInput.members, nas_provider: { ...nativeInput.members.nas_provider, include: ['France'] } } };
let changedFilter = mergeConfig(nativeAgain.main, nativeAgain.settings, selectConfig(nativeChangedFilter, []), true, [], nativeAgain.notUnderSanctions, nativeAgain);
check(join(',', changedFilter.patches.nas_provider.include) == 'France', 'native include filters replace rather than append old countries');
for (let oldFeed in [validateConfig(input), validateConfig(splitInput), validateConfig(legacy)])
	rejectsCode(() => mergeConfig({}, { config_version: '2' }, oldFeed, true), 'experimental_config_required', 'legacy schema cannot silently write obsolete native options');
let noRuleInput = { ...nativeInput, main: {}, notUnderSanctions: {}, settings: {}, replace_members: [] };
let nativeEmpty = { settings: { '.type': 'settings', config_version: '2' } };
rejectsCode(() => mergeConfig({}, nativeEmpty.settings, selectConfig(noRuleInput, []), true, [], {}, nativeEmpty),
	'invalid_native_reference', 'native member cannot target a missing empty rule');
let createdRulesInput = { ...noRuleInput, main: { enabled: '1' }, notUnderSanctions: { enabled: '1' } };
let createdRules = mergeConfig({}, nativeEmpty.settings, selectConfig(createdRulesInput, []), true, [], {}, nativeEmpty);
check(createdRules.patches.main.enabled == '1' && createdRules.patches.notUnderSanctions.enabled == '1', 'nonempty native rule patches create declared member targets');
let stolenMember = { ...nativeCurrent, main_provider: { '.type': 'member', section: 'other', source: 'old_source', role: 'server' } };
rejectsCode(() => mergeConfig(nativeCurrent.main, nativeCurrent.settings, nativeFeed, true, [], {}, stolenMember),
	'native_section_collision', 'native member id cannot steal another rule membership');
let dnsRows = [
	{ name: 'dns_cloudflare', type: 'doh', server: 'cloudflare-dns.com/dns-query' },
	{ name: 'dns_yandex', type: 'dot', server: 'common.dot.dns.yandex.net' },
	{ name: 'dns_provider', type: 'provider' }
];
let dnsInput = { ...createdRulesInput, dns_servers: dnsRows, settings: { dns_mode: 'order' } };
let dnsCurrent = { ...nativeAgain,
	dns_old: { '.type': 'dns_server', type: 'udp', server: '192.0.2.53' },
	dns_provider: { '.type': 'dns_server', type: 'udp', server: '192.0.2.54' }
};
let dnsFeed = selectConfig(dnsInput, []);
let dnsRuntime = { experimental: '0.8.9-r1', stable: '' };
let dnsMerged = mergeConfig(dnsCurrent.main, dnsCurrent.settings, dnsFeed, true, [], dnsCurrent.notUnderSanctions, dnsCurrent, dnsRuntime);
check(dnsMerged.native.types.dns_cloudflare == 'dns_server' && dnsMerged.patches.dns_provider.server == null,
	'DNS rows have explicit UCI type and provider removes a stale fixed address');
check(join(',', dnsMerged.native.dns.order) == 'dns_cloudflare,dns_yandex,dns_provider' &&
	join(',', dnsMerged.native.dns.delete_sections) == 'dns_old', 'DNS replacement preserves requested order and declares only obsolete DNS deletion');
check(dnsMerged.patches.settings.dns_mode == 'order', 'ordered DNS mode is a separate setting');
check(length(filter(configFields(dnsInput), field => field == 'settings.dns_servers')) == 1 &&
	index(configFields(dnsInput), 'settings.dns_mode') >= 0, 'DNS array exposes one checkbox plus independent mode');
for (let runtime in [null, {}, { experimental: '', stable: '0.7.24-r1' },
	{ experimental: '0.8.8-r1', stable: '' }, { experimental: '0.8.9-rc1', stable: '' },
	{ experimental: '0.8.9-r1', stable: '0.7.24-r1' }])
	rejectsCode(() => mergeConfig(dnsCurrent.main, dnsCurrent.settings, dnsFeed, true, [], dnsCurrent.notUnderSanctions, dnsCurrent, runtime),
		'experimental_dns_version_required', 'DNS requires an unambiguous installed Experimental version >=0.8.9');
for (let version in ['v0.8.9', '0.8.10-r2', '0.9.0-r1', '1.0.0'])
	check(mergeConfig(dnsCurrent.main, dnsCurrent.settings, dnsFeed, true, [], dnsCurrent.notUnderSanctions,
		dnsCurrent, { experimental: version, stable: '' }).native.dns != null, 'supported DNS package version: ' + version);
rejectsCode(() => mergeConfig(dnsCurrent.main, dnsCurrent.settings, dnsFeed, false, [], dnsCurrent.notUnderSanctions, dnsCurrent, dnsRuntime),
	'dns_delete_disabled', 'complete DNS replacement never partially applies while required deletion is forbidden');
let dnsCollision = { ...dnsCurrent, dns_cloudflare: { '.type': 'source', type: 'subscription', url: 'https://manual.example/sub' } };
rejectsCode(() => mergeConfig(dnsCurrent.main, dnsCurrent.settings, dnsFeed, true, [], dnsCurrent.notUnderSanctions, dnsCollision, dnsRuntime),
	'native_section_collision', 'DNS id cannot overwrite a source or another UCI type');
rejectsCode(() => validateConfig({ ...dnsInput, dns_servers: [{ name: 'provider', type: 'udp', server: '192.0.2.53' }] }),
	'native_section_collision', 'DNS and declared subscription ids cannot collide');
for (let rows in [[], null, [dnsRows[0], dnsRows[0]], [{ name: 'main', type: 'provider' }],
	[{ name: 'dns_bad', type: 'provider', server: '192.0.2.53' }],
	[{ name: 'dns_bad', type: 'dot', server: 'dns.example/path' }],
	[{ name: 'dns_bad', type: 'udp', server: '192.0.2.53:65536' }],
	[{ name: 'dns_bad', type: 'doh', server: 'https://dns.example/dns-query' }],
	[{ name: 'dns_bad', type: 'doh', server: 'dns.example/dns-query\noption injected' }],
	[{ name: 'dns_bad', type: 'doh', server: 'dns.example/dns-query', unknown: 'yes' }]])
	rejectsCode(() => selectConfig({ ...dnsInput, dns_servers: rows }, ['settings.dns_servers']),
		'invalid_dns_servers', 'even ignored DNS arrays require complete structural validation');
rejectsCode(() => selectConfig({ ...dnsInput, settings: { dns_mode: 'random' } }, ['settings.dns_mode']),
	'invalid_dns_mode', 'ignored DNS mode is still validated');
rejectsCode(() => selectConfig({ ...dnsInput, settings: { dns_mode: { value: 'order', delete: true } } }, ['settings.dns_mode']),
	'invalid_dns_mode', 'DNS mode rejects delete operations even when ignored');
let tooManyDns = [];
for (let i = 0; i < 33; i++) push(tooManyDns, { name: 'dns_' + i, type: 'udp', server: '192.0.2.53' });
rejectsCode(() => validateConfig({ ...dnsInput, dns_servers: tooManyDns }), 'invalid_dns_servers', 'DNS array is limited to 32 ordered servers');
let noDns = ['settings.dns_servers', 'settings.dns_mode'];
check(!mergeConfig(nativeAgain.main, nativeAgain.settings, selectConfig(dnsInput, noDns), true, noDns,
	nativeAgain.notUnderSanctions, nativeAgain).native.dns, 'both DNS checkboxes disabled preserve old-version compatibility and require no runtime query');
let modeOnly = selectConfig({ ...dnsInput, dns_servers: dnsRows }, ['settings.dns_servers']);
check(mergeConfig(nativeAgain.main, nativeAgain.settings, modeOnly, true, ['settings.dns_servers'],
	nativeAgain.notUnderSanctions, nativeAgain, dnsRuntime).native.dns.rows == null, 'DNS mode can apply independently without replacing rows');
rejectsCode(() => mergeConfig(nativeAgain.main, nativeAgain.settings, modeOnly, true, ['settings.dns_servers'],
	nativeAgain.notUnderSanctions, nativeAgain), 'experimental_dns_version_required', 'mode alone still requires actual installed DNS support');
let dnsAgain = {};
for (let name, values in dnsCurrent) dnsAgain[name] = { ...values };
for (let name in [...dnsMerged.native.delete_sections, ...dnsMerged.native.dns.delete_sections]) delete dnsAgain[name];
for (let name, patch in dnsMerged.patches) {
	dnsAgain[name] = { ...(dnsAgain[name] || {}), '.type': dnsMerged.native.types[name] || (name == 'settings' ? 'settings' : 'section') };
	for (let key, value in patch) { if (value == null) delete dnsAgain[name][key]; else dnsAgain[name][key] = value; }
}
let dnsRepeat = mergeConfig(dnsAgain.main, dnsAgain.settings, dnsFeed, true, [], dnsAgain.notUnderSanctions, dnsAgain, dnsRuntime);
check(!length(filter(keys(dnsRepeat.patches), name => length(keys(dnsRepeat.patches[name])))) &&
	!length(dnsRepeat.native.dns.delete_sections), 'DNS types, addresses, provider and mode merge idempotently');
let dnsExample = validateConfig(json(readfile('examples/experimental-dns.json')));
check(length(dnsExample.native.dns_servers) == 4 && dnsExample.settings.dns_mode.entry.value == 'order',
	'published synthetic DNS example passes the actual config validator');
printf('config: %d checks passed\n', passed);

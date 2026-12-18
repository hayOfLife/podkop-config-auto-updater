// Проверяем выбор команды и сообщения настоящего LuCI view с подставным RPC без доступа к роутеру
import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import vm from 'node:vm';

const source = readFileSync('package/luci-app-podkop-config-auto-updater/htdocs/luci-static/resources/view/podkop_config_auto_updater/main.js', 'utf8');
let checks = 0;
function element(tag, attributes, children) {
	return {tag, attributes, style: {}, children: Array.isArray(children) ? children : [children]};
}
function flatten(node) {
	return typeof node === 'string' ? node : (node?.textContent ?? (node?.children || []).map(flatten).join(' '));
}
function find(node, label) {
	if (node?.tag === 'button' && flatten(node) === label) return node;
	for (const child of node?.children || []) { const match = find(child, label); if (match) return match; }
}
async function fixture(exec, initial = {}, fields = ['main.future_option', 'settings.dns_server'], extraStatus = {}) {
	const calls = [], modals = [], modalContents = [], notifications = [], timers = new Map(), options = {};
	const settings = {...initial};
	const enabledNode = element('span', {}, []);
	let mapDescription;
	class FormMap {
		constructor(name, title, description) { mapDescription = description; }
		section() { return {option(type, name, title) { return options[name] = {title, choices: [], value(...args) { this.choices.push(args); }, depends() {}}; }}; }
		render() {
			const form = element('form', {}, Object.values(options).map(option => option.description));
			form.querySelector = selector => selector === '#podkop-updater-enabled' ? enabledNode : null;
			return Promise.resolve(form);
		}
	}
	const view = vm.runInNewContext('(function() {\n' + source + '\n})()', {
		E: element, view: {extend: value => value}, form: {Map: FormMap},
		uci: {load: () => Promise.resolve(), get: (config, section, key) => settings[key],
			set: (config, section, key, value) => { settings[key] = value; },
			unset: (config, section, key) => { delete settings[key]; }},
		fs: {exec(path, args) { calls.push([path, [...args]]); return exec(path, args); }},
		ui: {createHandlerFn: (owner, handler) => handler.bind(owner), hideModal() {},
			addNotification(title, node, type) { notifications.push({text: flatten(node), type}); },
			showModal(title, content) { modals.push(content.map(flatten).join(' ')); modalContents.push(content); }},
		poll: {add(fn, interval) { timers.set(fn, interval); }, remove(fn) { timers.delete(fn); }}
	});
	const tree = await view.render({enabled: true, software: {state: 'idle'}, fields, ...extraStatus});
	return {tree, calls, modals, modalContents, notifications, timers, options, enabledNode, settings, mapDescription, view};
}

{
	const configured = await fixture(() => Promise.resolve({code: 0, stdout: '{}'}));
	assert.deepEqual(configured.options.provider.choices.map(choice => choice[0]), ['browsec', 'subix', 'neovps']);
	assert.equal(configured.options.subscriptions_enabled.default, '1');
	assert.equal(configured.options.happ_user_agent.default, '1');
	assert.equal(configured.options.auto_attach_sources.default, '1');
	assert.equal(configured.options.password.password, true);
	assert.equal(configured.options.url.password, true);
	assert.equal(configured.options.login.modalonly, true);
	assert.equal(configured.options.password.modalonly, true);
	assert.equal(configured.options.url.modalonly, true);
	assert.match(configured.options.password.description, /HTTPS/);
	const failure = await fixture(() => Promise.resolve({code: 0, stdout: '{}'}), {}, [], {
		subscriptions_enabled: true,
		subscriptions: {state: 'error', accounts: {first: {provider: 'browsec', state: 'error', error: 'browsec_auth_failed'}}}
	});
	assert.match(flatten(failure.tree), /Не удалось войти в Browsec/);
	assert.match(flatten(failure.tree), /прежние серверы сохранены/i);
	const neoFailure = await fixture(() => Promise.resolve({code: 0, stdout: '{}'}), {}, [], {
		subscriptions_enabled: true,
		subscriptions: {state: 'error', accounts: {neo: {provider: 'neovps', state: 'error', error: 'neovps_no_servers'}}}
	});
	assert.match(flatten(neoFailure.tree), /NeoVPS:.*нет поддерживаемых серверов/);
}

for (const terminal of ['applied', 'unchanged', 'error']) {
	let current = {state: 'running', stage: 'restarting', operation: 'run.fixture'};
	let disconnected = false;
	const app = await fixture((path, args) => disconnected ? Promise.reject(new Error('private_rpc_error')) :
		Promise.resolve({code: 0, stdout: JSON.stringify(args[0] === 'update-start' ?
			{state: 'running', operation: 'run.fixture'} : current)}));
	await find(app.tree, 'Обновить сейчас').attributes.click();
	assert.deepEqual(app.calls.map(call => call[1]), [['update-start'], ['status']]);
	assert.match(flatten(app.tree), /Обновление выполняется: перезапуск Podkop/);
	assert.doesNotMatch(flatten(app.tree), /Обновление произошло|Последние изменения применены/);
	assert.equal(app.notifications.length, 0);
	const pollStatus = [...app.timers.entries()].find(([, interval]) => interval === 10)[0];
	disconnected = true;
	await pollStatus();
	assert.match(flatten(app.tree), /Не удалось получить состояние обновления/);
	assert.equal(app.notifications.length, 0);
	disconnected = false;
	current = {state: terminal, operation: 'run.fixture', time: 1793005324, error: 'update_interrupted'};
	await pollStatus();
	assert.equal(app.notifications.length, 1);
	assert.equal(app.notifications[0].type, terminal === 'error' ? 'error' : 'info');
	assert.match(app.notifications[0].text, terminal === 'error' ? /Применение не подтверждено/ : /Обновление произошло/);
	assert.doesNotMatch(flatten(app.tree), /private_rpc_error/);
	await pollStatus();
	assert.equal(app.notifications.length, 1);
	checks++;
}

const busyUpdate = await fixture((path, args) => Promise.resolve({code: 1, stdout: JSON.stringify({state: 'error', error: 'busy'})}));
await find(busyUpdate.tree, 'Обновить сейчас').attributes.click();
assert.deepEqual(busyUpdate.calls.map(call => call[1]), [['update-start']]);
assert.match(busyUpdate.notifications[0].text, /Уже выполняется другая операция/);
assert.equal(busyUpdate.notifications[0].type, 'error');
checks++;

const lostUpdate = await fixture(() => Promise.reject(new Error('private_rpc_error')));
await find(lostUpdate.tree, 'Обновить сейчас').attributes.click();
assert.match(flatten(lostUpdate.tree), /Результат обновления пока не подтверждён/);
assert.equal(lostUpdate.notifications.length, 0);
checks++;

let unrelatedStatus = {state: 'applied', operation: 'run.previous', time: 1793005324};
const unrelatedUpdate = await fixture((path, args) => Promise.resolve({code: 0, stdout: JSON.stringify(
	args[0] === 'update-start' ? {state: 'running', operation: 'run.current'} : unrelatedStatus)}));
await find(unrelatedUpdate.tree, 'Обновить сейчас').attributes.click();
assert.equal(unrelatedUpdate.notifications.length, 0);
assert.doesNotMatch(flatten(unrelatedUpdate.tree), /Последние изменения применены|Обновление произошло/);
unrelatedStatus = {state: 'applied', operation: 'run.current', time: 1793005330};
await [...unrelatedUpdate.timers.entries()].find(([, interval]) => interval === 10)[0]();
assert.equal(unrelatedUpdate.notifications.length, 1);
checks++;

for (const report of [
	{state: 'tested', downloaded: true, parsed: true, valid: true},
	{state: 'error', error: 'invalid_json', downloaded: true, parsed: false, valid: false},
	{state: 'error', error: 'invalid_schema', downloaded: true, parsed: true, valid: false},
	{state: 'error', error: 'download_failed', downloaded: false, parsed: false, valid: false},
	{state: 'error', error: 'busy'}
]) {
	const app = await fixture(() => Promise.resolve({code: report.valid ? 0 : 1, stdout: JSON.stringify(report)}));
	await find(app.tree, 'Тест соединения').attributes.click();
	assert.deepEqual(app.calls.map(call => call[1]), [['test']]);
	assert.match(app.modals.at(-1), report.valid ? /Тест соединения пройден/ : /Тест соединения не пройден/);
	assert.match(app.modals.at(-1), /Настройки Podkop не изменялись/);
	if (report.downloaded) assert.match(app.modals.at(-1), /Файл скачан: да/);
	if (report.parsed) assert.match(app.modals.at(-1), /JSON разобран: да/);
	checks++;
}

for (const failure of ['broken demo_secret_json', null]) {
	const app = await fixture(() => failure ? Promise.resolve({code: 1, stdout: failure}) : Promise.reject(new Error('demo_secret_rpc')));
	await find(app.tree, 'Тест соединения').attributes.click();
	assert.match(app.modals.at(-1), /не пройден/);
	assert.doesNotMatch(app.modals.at(-1), /demo_secret/);
	checks++;
}

for (const [label, target, variant, expected] of [
	['Обновить подкоп', 'podkop', 'stable', /Podkop обновлён/],
	['Обновить подкоп', 'podkop', 'experimental', /Podkop Experimental обновлён/],
	['Обновить себя', 'self', undefined, /Podkop config auto updater обновлён/]
]) {
	let finished = false;
	const app = await fixture((path, args) => Promise.resolve({code: 0, stdout: JSON.stringify({state: finished ? 'updated' : 'running', target, variant, stage: 'checking'})}));
	await find(app.tree, label).attributes.click();
	assert.deepEqual(app.calls.map(call => call[1]), [[target], ['status']]);
	assert.ok(app.calls.every(call => call[0].endsWith('/software')));
	assert.match(app.modals.at(-1), /продолжится в фоне/);
	if (variant === 'experimental') assert.match(app.modals.at(-1), /Podkop Experimental: проверка версии/);
	finished = true;
	const timer = [...app.timers.entries()].find(([, interval]) => interval === 3)[0];
	await timer();
	assert.match(app.modals.at(-1), expected);
	assert.equal(app.timers.has(timer), false);
	assert.deepEqual(app.calls.map(call => call[1]), [[target], ['status'], ['status'], ['versions']]);
	checks++;
}

for (const [variant, expected] of [[undefined, /Podkop: обновлений нет/], ['stable', /Podkop: обновлений нет/],
	['experimental', /Podkop Experimental: обновлений нет/]]) {
	const app = await fixture((path, args) => Promise.resolve({code: 0, stdout: JSON.stringify({
		state: args[0] === 'status' ? 'up_to_date' : 'running', target: 'podkop', variant,
		installed_version: '0.8.1-r1', available_version: '0.8.1-r1'
	})}));
	await find(app.tree, 'Обновить подкоп').attributes.click();
	assert.match(app.modals.at(-1), expected);
	assert.match(app.modals.at(-1), /Установлена: 0\.8\.1-r1; доступна: 0\.8\.1-r1/);
	assert.deepEqual(app.calls.map(call => call[1]), [['podkop'], ['status'], ['versions']]);
	checks++;
}

for (const [error, expected] of [
	['podkop_package_missing', /Не найден установленный пакет Podkop или Podkop Experimental/],
	['podkop_variant_conflict', /Одновременно установлены podkop и podkop-exp/],
	['unsupported_architecture', /архитектуру пакета Podkop Experimental/],
	['missing_package', /версии OpenWrt и архитектуры роутера/]
]) {
	const app = await fixture((path, args) => Promise.resolve({code: args[0] === 'status' ? 1 : 0,
		stdout: JSON.stringify({state: args[0] === 'status' ? 'error' : 'running', target: 'podkop', variant: 'experimental', error})}));
	await find(app.tree, 'Обновить подкоп').attributes.click();
	assert.match(app.modals.at(-1), expected);
	assert.deepEqual(app.calls.map(call => call[1]), [['podkop'], ['status'], ['versions']]);
	checks++;
}

for (const [details, expected] of [
	[{}, /файл обновления с GitHub/],
	[{download_file: 'release.json', curl_exit: 22, http_status: 403, download_attempts: 1}, /сведения о релизе.*HTTP 403/],
	[{download_file: 'podkop-exp-test.apk', curl_exit: 28, http_status: 200, download_attempts: 3}, /podkop-exp-test.apk.*Истёк срок.*HTTP 200.*Код curl 28.*Число попыток — 3/]
]) {
	const app = await fixture((path, args) => Promise.resolve({code: 0,
		stdout: JSON.stringify({state: args[0] === 'status' ? 'error' : 'running', target: 'podkop',
			variant: 'experimental', error: 'download_failed', ...details})}));
	await find(app.tree, 'Обновить подкоп').attributes.click();
	assert.match(app.modals.at(-1), expected);
	assert.doesNotMatch(app.modals.at(-1), /токен/i);
	checks++;
}

const missingConfig = await fixture(() => Promise.resolve({code: 1, stdout: JSON.stringify({state: 'error', error: 'podkop_missing'})}));
await find(missingConfig.tree, 'Тест соединения').attributes.click();
assert.match(missingConfig.modals.at(-1), /Сначала установите и настройте Podkop/);
checks++;

for (const [result, expected] of [
	[{code: 1, stdout: '', stderr: "Syntax error: Unable to compile module demo_secret"}, /ошибка компиляции ucode/],
	[{code: 1, stdout: '', stderr: 'demo_secret'}, /завершился без результата/],
	[new Error('RPC Access denied demo_secret'), /LuCI отказал/],
	[new Error('Request timed out demo_secret'), /LuCI не дождался/]
]) {
	const app = await fixture(() => result instanceof Error ? Promise.reject(result) : Promise.resolve(result));
	await find(app.tree, 'Тест соединения').attributes.click();
	assert.match(app.modals.at(-1), expected);
	assert.doesNotMatch(app.modals.at(-1), /demo_secret/);
	checks++;
}


for (const state of ['applied', 'unchanged', 'error']) {
 const stamp = 1792764000;
 const app = await fixture(() => Promise.resolve({stdout: JSON.stringify({state, time: stamp})}));
 const timer = [...app.timers.entries()].find(([, interval]) => interval === 10)[0];
 await timer();
 const text = flatten(app.tree);
 if (state === 'error') assert.doesNotMatch(text, /Обновление произошло/);
 else {
  assert.ok(text.includes('\nОбновление произошло: ' + new Date(stamp * 1000).toLocaleString('ru-RU')));
  assert.ok(app.tree.children.some(node => node?.attributes?.style === 'white-space: pre-line'));
 }
 checks++;
}

const statusApp = await fixture(() => Promise.resolve({stdout: JSON.stringify({enabled: false})}));
assert.match(statusApp.options.enabled.description, /id="podkop-updater-enabled"/);
assert.equal(statusApp.enabledNode.textContent, 'Программа "Podkop config auto updater" работает');
assert.equal(statusApp.enabledNode.style.color, '#22863a');
const statusTimer = [...statusApp.timers.entries()].find(([, interval]) => interval === 10)[0];
await statusTimer();
assert.equal(statusApp.enabledNode.textContent, 'Программа "Podkop config auto updater" выключена');
assert.equal(statusApp.enabledNode.style.color, '#b94a48');
assert.match(statusApp.options.github_token.description, /<a href="https:\/\/github.com/);
checks++;

for (const [error, expected] of [
	['download_http_unauthorized', /HTTP 401/], ['download_http_forbidden', /HTTP 403/],
	['download_http_not_found', /также означает отсутствие доступа/], ['download_http_rate_limited', /HTTP 429/],
	['download_timeout', /Истёк срок/], ['download_dns_failed', /IP-адрес сервера/],
	['download_certificate_failed', /не прошёл проверку/]
]) {
	const app = await fixture(() => Promise.resolve({code: 1, stdout: JSON.stringify({state: 'error', error, downloaded: false, parsed: false, valid: false})}));
	await find(app.tree, 'Тест соединения').attributes.click();
	assert.match(app.modals.at(-1), expected);
	checks++;
}
const selection = await fixture(() => Promise.resolve({}), {ignored_options: ['settings.dns_server']});
assert.equal(selection.options._apply_main_user_domains.cfgvalue('main'), '1');
assert.equal(selection.options._apply_main_future_option.cfgvalue('main'), '1');
assert.equal(selection.options._apply_settings_dns_server.cfgvalue('main'), '0');
assert.equal(selection.options._heading_main.cfgvalue(), '<h3>Секция MAIN</h3>');
assert.equal(selection.options._heading_notUnderSanctions.cfgvalue(), '<h3>Секция notUnderSanctions</h3>');
assert.equal(selection.options._heading_settings.cfgvalue(), '<h3>Общие настройки Podkop</h3>');
const fieldOrder = Object.keys(selection.options);
assert.ok(fieldOrder.indexOf('_apply_main_future_option') < fieldOrder.indexOf('_heading_notUnderSanctions'));
assert.ok(fieldOrder.indexOf('_apply_notUnderSanctions_user_domains') > fieldOrder.indexOf('_heading_notUnderSanctions'));
assert.ok(fieldOrder.indexOf('_apply_notUnderSanctions_user_domains') < fieldOrder.indexOf('_heading_settings'));
assert.ok(fieldOrder.indexOf('_apply_settings_dns_server') > fieldOrder.indexOf('_heading_settings'));
selection.options._apply_main_user_domains.write('main', '0');
assert.deepEqual([...selection.settings.ignored_options], ['settings.dns_server', 'main.user_domains']);
selection.options._apply_settings_dns_server.write('main', '1');
assert.deepEqual([...selection.settings.ignored_options], ['main.user_domains']);
selection.options._apply_main_user_domains.write('main', '1');
assert.equal(selection.settings.ignored_options, undefined);
assert.equal(selection.calls.length, 0);
checks++;

const twoSections = await fixture(() => Promise.resolve({}), {
	ignored_options: ['main.user_domains_text', 'notUnderSanctions.user_subnets_text', 'settings.dns_server']
}, ['main.user_domains_text', 'notUnderSanctions.user_domains_text', 'notUnderSanctions.user_domains',
	'notUnderSanctions.future_option', 'other.user_domains']);
assert.match(twoSections.mapDescription, /main, notUnderSanctions/);
assert.match(twoSections.mapDescription, /доступность всех этих сервисов он не проверяет/);
for (const field of Object.keys(twoSections.options).filter(field => field.startsWith('_apply_main_'))) {
	const paired = twoSections.options[field.replace('_apply_main_', '_apply_notUnderSanctions_')];
	assert.equal(paired.title, twoSections.options[field].title);
	assert.equal(paired.default, '1');
}
assert.equal(twoSections.options._apply_main_user_domains.cfgvalue('main'), '0');
assert.equal(twoSections.options._apply_notUnderSanctions_user_domains.cfgvalue('main'), '1');
assert.equal(twoSections.options._apply_notUnderSanctions_user_subnets.cfgvalue('main'), '0');
assert.equal(twoSections.options._apply_notUnderSanctions_future_option.cfgvalue('main'), '1');
assert.equal(twoSections.options._apply_main_user_domains_text, undefined);
assert.equal(twoSections.options._apply_notUnderSanctions_user_domains_text, undefined);
assert.equal(twoSections.options._apply_other_user_domains, undefined);
twoSections.options._apply_notUnderSanctions_user_domains.write('main', '0');
assert.deepEqual([...twoSections.settings.ignored_options], [
	'main.user_domains', 'notUnderSanctions.user_subnets', 'settings.dns_server', 'notUnderSanctions.user_domains'
]);
twoSections.options._apply_main_user_domains.write('main', '1');
assert.equal(twoSections.options._apply_notUnderSanctions_user_domains.cfgvalue('main'), '0');
assert.equal(twoSections.options._apply_settings_dns_server.cfgvalue('main'), '0');
assert.equal(twoSections.calls.length, 0);
checks++;

for (const [error, expected] of [
	['invalid_comment', /заголовке группы/], ['comments_require_text', /текстовый тип списка/],
	['section_move_blocked', /Перенос между main и notUnderSanctions заблокирован/],
	['empty_proxy_pool', /main или notUnderSanctions осталась бы без серверов URLTest/]
]) {
	const app = await fixture(() => Promise.resolve({code: 1,
		stdout: JSON.stringify({state: 'error', error, downloaded: true, parsed: true, valid: false})}));
	await find(app.tree, 'Тест соединения').attributes.click();
	assert.match(app.modals.at(-1), expected);
	assert.match(app.modals.at(-1), /Настройки Podkop не изменялись/);
	checks++;
}

const totals = await fixture(() => Promise.resolve({stdout: JSON.stringify({state: 'applied', counts: {
	'main.user_domains': {added: 2, removed: 3, pending: 0},
	'notUnderSanctions.user_domains': {added: 5, removed: 1, pending: 4},
	settings: {added: 1, removed: 0, pending: 0}
}})}));
const totalsTimer = [...totals.timers.entries()].find(([, interval]) => interval === 10)[0];
await totalsTimer();
assert.match(flatten(totals.tree), /Добавлено: 8, удалено: 4, удалений пропущено: 4/);
checks++;

for (const [state, expected] of [
	['healthy', /дошёл до проверки авторизации/], ['checking', /Проверяется соединение/],
	['region_blocked', /отклонил запрос из-за региона/], ['network_error', /Сетевая ошибка/],
	['rate_limited', /HTTP 429.*Проверки отложены/], ['service_error', /ошибку сервиса/],
	['unknown', /доступность не подтверждена/], ['route_unconfirmed', /Маршрут проверки не подтверждён/],
	['not_configured', /ещё не настроена/], ['disabled', /Выключен/],
	['error', /Не удалось выполнить контроль/], ['no_eligible_nodes', /Не найден узел/],
	['switched', /выбран другой узел/], ['selection_changed', /изменён вне программы/]
]) {
	const app = await fixture(() => Promise.resolve({stdout: JSON.stringify({enabled: true,
		openai_check_enabled: true, health: {state}})}));
	const healthNode = app.tree.children.find(node => node?.attributes?.id === 'podkop-updater-openai-status');
	assert.equal(app.options.openai_check_enabled.default, '1');
	assert.equal(app.options.openai_check_enabled.title, 'Контролировать доступ к OpenAI');
	assert.match(app.options.openai_check_enabled.description, /раз в 3 минуты без API-ключа/);
	assert.match(app.options.openai_check_enabled.description, /только в notUnderSanctions/);
	assert.match(app.options.openai_check_enabled.description, /вместо URLTest/);
	assert.equal(app.options._apply_openai_check_enabled, undefined);
	assert.equal(app.tree.children.indexOf(healthNode), 2);
	const timer = [...app.timers.entries()].find(([, interval]) => interval === 10)[0];
	await timer();
	assert.match(flatten(healthNode), expected);
	assert.deepEqual(app.calls.map(call => call[1]), [['status']]);
	checks++;
}

for (const [enabled, openaiEnabled, expected] of [
	[false, true, /выключен вместе с программой/], [true, false, /Контроль OpenAI выключен/]
]) {
	const app = await fixture(() => Promise.resolve({stdout: JSON.stringify({enabled,
		openai_check_enabled: openaiEnabled, health: {state: 'healthy', selected: 'notUnderSanctions-29-out'}})}));
	await [...app.timers.entries()].find(([, interval]) => interval === 10)[0]();
	const text = flatten(app.tree.children.find(node => node?.attributes?.id === 'podkop-updater-openai-status'));
	assert.match(text, expected);
	assert.doesNotMatch(text, /дошёл до проверки авторизации|notUnderSanctions-29-out/);
	checks++;
}

for (const [error, expected] of [
	['api_unavailable', /с API Podkop/], ['invalid_runtime', /конфигурация Podkop не подходит/],
	['selection_failed', /не подтвердил переключение/], ['io_failed', /обработать временные данные/],
	['demo_secret', /Не удалось выполнить контроль/]
]) {
	const app = await fixture(() => Promise.resolve({stdout: JSON.stringify({enabled: true,
		openai_check_enabled: true, health: {state: 'error', error, body: 'demo_secret',
			selected: 'vless://demo_secret@example.test:443'}})}));
	await [...app.timers.entries()].find(([, interval]) => interval === 10)[0]();
	const text = flatten(app.tree.children.find(node => node?.attributes?.id === 'podkop-updater-openai-status'));
	assert.match(text, expected);
	assert.doesNotMatch(text, /demo_secret|vless:/);
	checks++;
}

for (const [enabled, openaiEnabled] of [[false, true], [true, false]]) {
	const app = await fixture(() => Promise.resolve({stdout: JSON.stringify({enabled,
		openai_check_enabled: openaiEnabled, health: {state: 'error', error: 'api_unavailable', next_check: 1792764180}})}));
	await [...app.timers.entries()].find(([, interval]) => interval === 10)[0]();
	const text = flatten(app.tree.children.find(node => node?.attributes?.id === 'podkop-updater-openai-status'));
	assert.match(text, /Контроль OpenAI выключен/);
	assert.match(text, /Возврат прежнего выбора не подтверждён/);
	assert.match(text, /Не удалось связаться с API Podkop/);
	assert.match(text, /Следующая попытка:/);
	assert.doesNotMatch(text, /Следующая проверка:/);
	checks++;
}

for (const httpStatus of [200, 401]) {
	const app = await fixture(() => Promise.resolve({stdout: JSON.stringify({enabled: true,
		openai_check_enabled: true, health: {state: 'unknown', http_status: httpStatus,
			checked_at: 1792764000, next_check: 1792764180, selected: 'notUnderSanctions-29-out'}})}));
	await [...app.timers.entries()].find(([, interval]) => interval === 10)[0]();
	const text = flatten(app.tree.children.find(node => node?.attributes?.id === 'podkop-updater-openai-status'));
	assert.match(text, /доступность не подтверждена/);
	assert.doesNotMatch(text, /дошёл до проверки авторизации/);
	assert.ok(text.includes('\nПоследняя проверка: ' + new Date(1792764000 * 1000).toLocaleString('ru-RU')));
	assert.ok(text.includes('\nСледующая проверка: ' + new Date(1792764180 * 1000).toLocaleString('ru-RU')));
	assert.match(text, /Узел: notUnderSanctions-29-out/);
	checks++;
}

const disconnected = await fixture(() => Promise.reject(new Error('demo_secret_rpc')));
await [...disconnected.timers.entries()].find(([, interval]) => interval === 10)[0]();
const disconnectedText = flatten(disconnected.tree.children.find(node => node?.attributes?.id === 'podkop-updater-openai-status'));
assert.match(disconnectedText, /не удалось получить состояние с роутера/);
assert.doesNotMatch(disconnectedText, /demo_secret/);
checks++;
const experimentalFields = await fixture(() => Promise.resolve({code: 0, stdout: '{}'}), {}, [
	'sources.provider.url', 'members.nas_provider.include', 'members.nas_provider.exclude',
	'membership.notUnderSanctions', 'sources.invalid-id.url', 'other.provider.url'
]);
assert.equal(experimentalFields.options._apply_sources_provider_url.title, 'provider: Ссылка на подписку');
assert.equal(experimentalFields.options._apply_members_nas_provider_include.title, 'nas_provider: Имя содержит');
assert.equal(experimentalFields.options._apply_members_nas_provider_exclude.title, 'nas_provider: Имя не содержит');
assert.equal(experimentalFields.options._apply_membership_notUnderSanctions.default, '1');
assert.equal(experimentalFields.options['_apply_sources_invalid-id_url'], undefined);
assert.equal(experimentalFields.options._apply_other_provider_url, undefined);
experimentalFields.options._apply_sources_provider_url.write('main', '0');
assert.deepEqual([...experimentalFields.settings.ignored_options], ['sources.provider.url']);
checks++;

for (const [selected, visible] of [['provider: 🇩🇪 Germany', true], ['vless://demo_secret@example.test:443', false]]) {
	const app = await fixture(() => Promise.resolve({stdout: JSON.stringify({enabled: true,
		openai_check_enabled: true, health: {state: 'healthy', selected}})}));
	await [...app.timers.entries()].find(([, interval]) => interval === 10)[0]();
	const text = flatten(app.tree.children.find(node => node?.attributes?.id === 'podkop-updater-openai-status'));
	assert.equal(text.includes(selected), visible);
	checks++;
}

let resetStatus = {state: 'running', action: 'reset', stage: 'reset_downloading', operation: 'run.reset'};
const reset = await fixture((path, args) => Promise.resolve({code: 0, stdout: JSON.stringify(resetStatus)}));
await find(reset.tree, 'Сбросить настройки подкоп к стандартным').attributes.click();
assert.equal(reset.calls.length, 0);
assert.match(reset.modals.at(-1), /удалены все текущие правила, источники подписок/);
assert.match(reset.modals.at(-1), /VPN-соединение может прерваться/);
assert.match(reset.modals.at(-1), /следующее автоматическое обновление может снова применить/);
find({children: reset.modalContents.at(-1)}, 'Отмена').attributes.click();
assert.equal(reset.calls.length, 0);
await find(reset.tree, 'Сбросить настройки подкоп к стандартным').attributes.click();
await find({children: reset.modalContents.at(-1)}, 'Сбросить').attributes.click();
assert.deepEqual(reset.calls.map(call => call[1]), [['reset-start'], ['status']]);
assert.match(flatten(reset.tree), /Сброс выполняется: скачивание штатного конфига/);
assert.equal(reset.notifications.length, 0);
resetStatus = {state: 'reset', action: 'reset', operation: 'run.reset', time: 1793790000};
await [...reset.timers.entries()].find(([, interval]) => interval === 10)[0]();
assert.match(reset.notifications.at(-1).text, /Штатные настройки Podkop восстановлены/);
assert.match(reset.notifications.at(-1).text, /Сброс выполнен:/);
checks++;

const dnsOptions = await fixture(() => Promise.resolve({code: 0, stdout: '{}'}), {}, ['settings.dns_servers', 'settings.dns_mode']);
for (const name of ['_apply_settings_dns_servers', '_apply_settings_dns_mode']) {
	assert.match(dnsOptions.options[name].title, /Experimental 0\.8\.9\+/);
	assert.match(dnsOptions.options[name].description, /проверяет версию установленного пакета/);
	assert.equal(dnsOptions.options[name].default, '1');
}
dnsOptions.options._apply_settings_dns_servers.write('main', '0');
assert.deepEqual([...dnsOptions.settings.ignored_options], ['settings.dns_servers']);
assert.equal(dnsOptions.calls.length, 0);
checks++;

const oldDnsVersion = await fixture((path, args) => Promise.resolve({code: 0, stdout: JSON.stringify(args[0] === 'update-start' ?
	{state: 'running', operation: 'run.dns'} : {state: 'error', operation: 'run.dns', error: 'experimental_dns_version_required'})}));
await find(oldDnsVersion.tree, 'Обновить сейчас').attributes.click();
assert.match(oldDnsVersion.notifications.at(-1).text, /требуют Podkop Experimental 0\.8\.9 или новее/);
assert.match(oldDnsVersion.notifications.at(-1).text, /Настройки не применены/);
checks++;

for (const [versions, expected] of [
	[{state: 'versions', updater_version: '0.3.2-r1', stable_version: '0.7.24-r1', errors: {}}, /Podkop: версия 0\.7\.24-r1/],
	[{state: 'versions', updater_version: '0.3.2-r1', experimental_version: '0.8.9-r1', errors: {}}, /Podkop Experimental: версия 0\.8\.9-r1/],
	[{state: 'versions', updater_version: '0.3.2-r1', errors: {}}, /Podkop: версия не определена/],
	[{state: 'unavailable'}, /Podkop: версия недоступна/],
	[{state: 'versions', updater_version: '0.3.2-r1', errors: {stable: 'package_query_failed'}}, /Не удалось определить версию обычного Podkop/]
]) {
	const app = await fixture(() => Promise.resolve({}), {}, [], {software_versions: versions,
		software: {state: 'error', error: 'podkop_missing'}});
	const text = flatten(app.tree);
	assert.match(text, expected);
	assert.match(text, /Последняя попытка обновления: Сначала установите и настройте Podkop/);
	if (versions.updater_version) assert.match(text, /Podkop config auto updater: версия 0\.3\.2-r1/);
	assert.doesNotMatch(text, /Podkop: не установлен/);
	assert.equal(app.calls.length, 0);
	checks++;
}

const bothVersions = await fixture(() => Promise.resolve({}), {}, [], {software_versions: {state: 'versions',
	updater_version: '0.3.2-r1', stable_version: '0.7.24-r1', experimental_version: '0.8.9-r1', errors: {}}});
assert.match(flatten(bothVersions.tree), /Podkop: версия 0\.7\.24-r1/);
assert.match(flatten(bothVersions.tree), /Podkop Experimental: версия 0\.8\.9-r1/);
checks++;

for (const failVersions of [false, true]) {
	const app = await fixture((path, args) => args[0] === 'versions' ?
		(failVersions ? Promise.reject(new Error('private_rpc_error')) : Promise.resolve({code: 0, stdout: JSON.stringify({
			state: 'versions', updater_version: '0.3.2-r1', experimental_version: '0.8.9-r1', errors: {}})})) :
		Promise.resolve({code: 0, stdout: JSON.stringify({state: 'idle', enabled: true})}));
	const status = await app.view.load();
	assert.deepEqual(app.calls.map(call => call[1]), [['status'], ['status'], ['versions']]);
	assert.equal(status.software_versions.state, failVersions ? 'unavailable' : 'versions');
	if (!failVersions) assert.equal(status.software_versions.experimental_version, '0.8.9-r1');
	checks++;
}

let installedSelf = '0.3.1-r1';
const refreshedVersions = await fixture((path, args) => Promise.resolve({code: 0, stdout: JSON.stringify(args[0] === 'versions' ?
	{state: 'versions', updater_version: installedSelf, experimental_version: '0.8.9-r1', errors: {}} :
	{state: args[0] === 'self' ? 'running' : 'updated', target: 'self'})}), {}, [], {software_versions: {
	state: 'versions', updater_version: installedSelf, experimental_version: '0.8.9-r1', errors: {}}});
assert.match(flatten(refreshedVersions.tree), /Podkop config auto updater: версия 0\.3\.1-r1/);
installedSelf = '0.3.2-r1';
await find(refreshedVersions.tree, 'Обновить себя').attributes.click();
assert.match(flatten(refreshedVersions.tree), /Podkop config auto updater: версия 0\.3\.2-r1/);
assert.deepEqual(refreshedVersions.calls.map(call => call[1]), [['self'], ['status'], ['versions']]);
checks++;

console.log(`LuCI actions: ${checks} command routing, popup, selection and background completion scenarios passed`);

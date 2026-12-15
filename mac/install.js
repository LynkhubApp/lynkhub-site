const source = document.querySelector('#source');
const sha = source.dataset.sha256;
if (!/^[a-f0-9]{64}$/.test(sha)) throw new Error('Invalid script digest');
const origin = location.origin === 'https://backup.lynkhub.ru' ? location.origin : 'https://lynkhub.ru';
const scriptUrl = new URL('/mac/install-lynk-hub-mac-v1.sh', origin);

const address = document.querySelector('#address');
const command = document.querySelector('#command');
const copy = document.querySelector('#copy');
const status = document.querySelector('#status');
const addressError = document.querySelector('#address-error');
const dialog = document.querySelector('#script-dialog');
const code = document.querySelector('#script-code');
const scriptStatus = document.querySelector('#script-status');
source.href = scriptUrl.href;

document.querySelector('#view-script').addEventListener('click', async () => {
  dialog.showModal();
  if (code.textContent) {
    return;
  }
  scriptStatus.textContent = 'Загружаю скрипт…';
  try {
    const response = await fetch(scriptUrl);
    if (!response.ok) {
      throw new Error('Script unavailable');
    }
    const bytes = await response.arrayBuffer();
    const digest = new Uint8Array(await crypto.subtle.digest('SHA-256', bytes));
    if (Array.from(digest, byte => byte.toString(16).padStart(2, '0')).join('') !== sha) {
      throw new Error('Script digest mismatch');
    }
    code.textContent = new TextDecoder().decode(bytes);
    source.href = URL.createObjectURL(new Blob([bytes], {type: 'text/plain'}));
    source.download = scriptUrl.pathname.split('/').pop();
    source.hidden = false;
    code.parentElement.hidden = false;
    scriptStatus.textContent = '';
  } catch {
    scriptStatus.textContent = 'Не удалось загрузить или проверить скрипт. Обновите страницу и попробуйте ещё раз.';
  }
});

function validDeviceAddress(value) {
  const [ip, port, ...extra] = value.split(':');
  if (extra.length || (port !== undefined && port !== '5555' && port !== '5556')) {
    return false;
  }

  const octets = ip.split('.');
  if (octets.length !== 4 || octets.some(part => !/^(?:0|[1-9][0-9]{0,2})$/.test(part) || +part > 255)) {
    return false;
  }

  const [first, second] = octets.map(Number);
  return first === 10 || (first === 172 && second >= 16 && second <= 31) || (first === 192 && second === 168);
}

function updateCommand() {
  const value = address.value.trim();
  const invalid = Boolean(value) && !validDeviceAddress(value);
  address.setAttribute('aria-invalid', String(invalid));
  addressError.textContent = invalid ? 'Введите локальный IPv4-адрес. Допустимые порты: 5555 и 5556.' : '';
  copy.disabled = invalid;
  status.textContent = '';

  const target = value ? " '" + value + "'" : '';
  command.value = invalid ? '' : [
    '( file=$(/usr/bin/mktemp -t lynkhub-install) || exit 1;',
    'trap \'/bin/rm -f -- "$file"\' EXIT;',
    'if /usr/bin/curl --disable --fail --silent --show-error --max-time 60 --proto \'=https\' --output "$file" \'' + scriptUrl.href + '\' &&',
    'hash=$(LC_ALL=C /usr/bin/shasum -a 256 < "$file") && [ "${hash%% *}" = \'' + sha + '\' ];',
    'then /bin/bash "$file"' + target + ';',
    'else echo "Не удалось загрузить или проверить установщик. Обновите страницу и скопируйте команду заново."; exit 1; fi )'
  ].join(' ');
}

address.addEventListener('input', updateCommand);
copy.addEventListener('click', async () => {
  const currentCommand = command.value;
  try {
    await navigator.clipboard.writeText(currentCommand);
    if (command.value === currentCommand) {
      status.textContent = 'Команда скопирована.';
    }
  } catch {
    command.focus();
    command.select();
    status.textContent = 'Команда выделена. Нажмите ⌘C, чтобы скопировать.';
  }
});
updateCommand();

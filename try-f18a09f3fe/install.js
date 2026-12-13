const iphone = document.body.dataset.platform === "iphone";
const windows = document.body.dataset.platform === "windows";
const scriptName = document.querySelector("#source").getAttribute("href");
const loopback = location.hostname === '127.0.0.1' || location.hostname === 'localhost';
const localPreview = loopback && ['http:', 'https:'].includes(location.protocol);
const scriptUrl = new URL(scriptName, localPreview ? location.href : 'https://lynkhub.ru/try-f18a09f3fe/');
const protocol = scriptUrl.protocol.slice(0, -1);

const address = document.querySelector('#address');
const command = document.querySelector('#command');
const copy = document.querySelector('#copy');
const status = document.querySelector('#status');
const addressError = document.querySelector('#address-error');
const dialog = document.querySelector('#script-dialog');
const code = document.querySelector('#script-code');
const scriptStatus = document.querySelector('#script-status');
const source = document.querySelector('#source');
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
    code.textContent = await response.text();
    code.parentElement.hidden = false;
    scriptStatus.textContent = '';
  } catch {
    scriptStatus.textContent = 'Не удалось открыть скрипт. Закройте окно и попробуйте ещё раз.';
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

function windowsCommand(address) {
  const target = address ? " -Address '" + address + "'" : '';
  return [
    "& { $file = Join-Path ([IO.Path]::GetTempPath()) ('lynkhub-' + [guid]::NewGuid().ToString('N') + '.ps1');",
    "try { Invoke-WebRequest -UseBasicParsing -Uri '" + scriptUrl.href + "' -OutFile $file -ErrorAction Stop;",
    "& $file" + target + " } catch [System.Management.Automation.PSSecurityException] {",
    "Write-Host 'Windows запретила запуск скрипта. Если это рабочий компьютер, обратитесь к администратору.'",
    "} catch { Write-Host 'Не удалось скачать установщик. Проверьте подключение к интернету.' }",
    "finally { Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue } }"
  ].join(' ');
}

function iphoneCommand(target) {
  const sha = source.dataset.sha256;
  return [
    '( f=$(mktemp) || exit 1;',
    'trap \'rm -f "$f"\' EXIT;',
    'if wget -q -T 45 -O "$f" ' + scriptUrl.href + ' &&',
    'echo "' + sha + '  $f" | sha256sum -c - >/dev/null 2>&1;',
    'then sh "$f"' + target + ';',
    'else echo "Не удалось загрузить или проверить установщик. Обновите страницу и скопируйте команду заново."; fi )'
  ].join(' ');
}

function updateCommand() {
  const value = address.value.trim();
  const invalid = Boolean(value) && !validDeviceAddress(value);
  address.setAttribute('aria-invalid', String(invalid));
  addressError.textContent = invalid ? 'Введите локальный IPv4-адрес. Допустимые порты: 5555 и 5556.' : '';
  copy.disabled = invalid;
  status.textContent = '';

  const target = value ? " '" + value + "'" : '';
  command.value = invalid ? '' : iphone ? iphoneCommand(target) : windows ? windowsCommand(value) : [
    '( file=$(/usr/bin/mktemp -t lynkhub-install)',
    'trap \'/bin/rm -f -- "$file"\' EXIT',
    '/usr/bin/curl --disable --fail --silent --show-error --proto \'=' + protocol + '\' --output "$file" \'' + scriptUrl.href + '\'',
    '/bin/bash "$file"' + target + ' )'
  ].join(' && ');
}

address.addEventListener('input', updateCommand);
copy.addEventListener('click', async () => {
  const currentCommand = command.value;
  try {
    await navigator.clipboard.writeText(currentCommand);
    if (command.value === currentCommand) {
      status.textContent = iphone ? 'Команда скопирована. Теперь откройте iSH Shell.' : 'Команда скопирована.';
    }
  } catch {
    if (iphone) command.closest('details').open = true;
    command.focus();
    command.select();
    if (iphone) {
      status.textContent = 'Удерживайте палец на команде и нажмите «Скопировать».';
      return;
    }
    status.textContent = windows
      ? 'Команда выделена. Нажмите Ctrl+C, чтобы скопировать.'
      : 'Команда выделена. Нажмите ⌘C, чтобы скопировать.';
  }
});
updateCommand();

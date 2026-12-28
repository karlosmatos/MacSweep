const $ = (selector) => document.querySelector(selector)
const theme = $('#theme')
function setTheme(dark) {
  document.documentElement.classList.toggle('dark', dark)
  theme.setAttribute('aria-pressed', String(dark))
}
let preference = matchMedia('(prefers-color-scheme: dark)').matches
try {
  const saved = localStorage.getItem('macsweep:theme')
  if (saved) preference = saved === 'dark'
} catch {
  /* Local storage may be disabled. Keep the system preference. */
}
setTheme(preference)
theme.onclick = () => {
  const dark = !document.documentElement.classList.contains('dark')
  setTheme(dark)
  try {
    localStorage.setItem('macsweep:theme', dark ? 'dark' : 'light')
  } catch {
    console.info('Theme applies to this page only.')
  }
}

// The example uses tenths of a GB so every combination adds up exactly.
const capacity = 5000
const initialFree = 864
const options = [...document.querySelectorAll('fieldset input')]
const sweep = $('#sweep')
let completed = false
function size(value) {
  return (value / 10).toFixed(1) + ' GB'
}
function render() {
  const selected = options.reduce(
    (total, item) => total + (item.checked ? Number(item.value) : 0),
    0
  )
  const free = initialFree + (completed ? selected : 0)
  const remaining = capacity - initialFree - selected
  $('#free').textContent = size(free)
  $('#gain').textContent = completed
    ? size(selected) + ' freed'
    : size(selected) + ' selected'
  $('.used').style.transform = 'scaleX(' + remaining / capacity + ')'
  $('.savings').style.transform = 'scaleX(' + (capacity - free) / capacity + ')'
  $('fieldset').disabled = completed
  sweep.disabled = !selected
  $('#sweep span').textContent = completed
    ? 'Reset demo'
    : 'Free up ' + size(selected)
  $('#status').textContent = completed
    ? 'Demo complete. ' + size(free) + ' free on the sample disk.'
    : 'Sample data only. Your files stay untouched.'
}
$('fieldset').onchange = render
sweep.onclick = () => {
  completed = !completed
  if (!completed) options.forEach((item) => (item.checked = true))
  render()
}
render()

const tabs = document.querySelectorAll('.tabs button')
tabs.forEach(
  (tab) =>
    (tab.onclick = () => {
      tabs.forEach((item) =>
        item.setAttribute('aria-pressed', String(item === tab))
      )
      $('.showcase').dataset.view = tab.dataset.view
    })
)

const copy = $('button.copy')
let timer
copy.onclick = async () => {
  const text = copy.querySelector('code').textContent
  try {
    await navigator.clipboard.writeText(text)
    clearTimeout(timer)
    copy.classList.add('copied')
    copy.setAttribute('aria-label', 'Copied')
    timer = setTimeout(() => {
      copy.classList.remove('copied')
      copy.setAttribute('aria-label', 'Copy ' + text)
    }, 1800)
  } catch {
    window.prompt('Copy the Homebrew command', text)
  }
}

// The latest release from GitHub: version, download size and what changed.
// The page keeps its built-in values when the API can't be reached (60 requests an hour per visitor).
async function showRelease() {
  const response = await fetch(
    'https://api.github.com/repos/karlosmatos/MacSweep/releases/latest'
  )
  if (!response.ok) return
  const release = await response.json()
  const version = release.tag_name.replace(/^v/, '')
  $('#release').textContent = 'MacSweep ' + version
  const dmg = release.assets.find((asset) => asset.name === 'MacSweep.dmg')
  if (dmg) $('#size').textContent = (dmg.size / 1e6).toFixed(1) + ' MB'
  const changes = (release.body || '')
    .split('\n')
    .filter((line) => line.startsWith('- '))
    .map((line) => line.slice(2).trim())
  if (!changes.length) return
  const list = $('#changes-list')
  for (const change of changes) {
    const item = document.createElement('li')
    item.textContent = change
    list.append(item)
  }
  $('#changes-title').textContent = 'What’s new in ' + version
  $('#changes').hidden = false
}
showRelease().catch(() => {})

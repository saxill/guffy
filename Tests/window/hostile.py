"""Opens a file whose texts are HTML and checks that none of it became part of the page."""
def steps(rig):
    yield "document.querySelector('main.on')"
    rig.js("document.getElementById('inside').click()")
    for tab in ("facts", "template", "tensors", "fields"):
        rig.js(f"document.querySelector('[data-tab={tab}]').click()")
        yield 0.3
        rig.picture("hostile-" + tab)
    def model_text():
        rig.js("""estimate = ''; ready = true; show('chat'); say('hi'); for (const t of ['<img src=x onerror=alert(1)>', ' **bold** `<b>x</b>`\\n- <script>1</scr' + 'ipt>\\n']) written(t)""")
    model_text()
    yield 0.5
    rig.picture("hostile-chat")
    yield ("document.querySelectorAll('img, script:not([nonce]), iframe, a').length === 0 && document.title !== 'pwned'"
           " && document.querySelector('.it').textContent.includes('<img src=x')")
    print("nothing from the file became part of the page")
    # The page's own rules also stop any request.
    rig.js("fetch('https://example.com').then(() => window.net = 'open', () => window.net = 'closed')")
    yield "window.net === 'closed'"
    print("the page has no network")

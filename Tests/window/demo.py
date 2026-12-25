"""Films a short tour: the popup, a look inside, then a real answer from a real model."""
QUESTION = "Write two sentences about the sea."

def steps(rig):
    yield "document.querySelector('main.on')"
    yield 0.3
    rig.film(True)
    yield 2.6
    rig.js("document.getElementById('inside').click()")
    yield 1.5
    rig.js("document.querySelector('[data-tab=template]').click()")
    yield 1.4
    rig.js("document.querySelector('[data-tab=tensors]').click()")
    yield 1.5
    rig.js("document.querySelector('#look [data-back]').click()")
    yield 1.0
    rig.js("document.getElementById('load').click()")
    yield "!document.getElementById('send').disabled"
    yield 1.2
    for i in range(1, len(QUESTION) + 1):
        rig.js(f"document.getElementById('say').value = {QUESTION[:i]!r}")
        yield 0.035
    yield 0.4
    rig.js("document.getElementById('ask').requestSubmit()")
    yield "document.getElementById('send').textContent === 'Stop'"
    yield "document.getElementById('send').textContent === 'Send'"
    yield 3.0
    rig.film(False)
    yield 0.3

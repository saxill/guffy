"""Loads the model, asks two things and takes pictures."""
def steps(rig):
    yield "document.querySelector('main.on')"
    rig.js("document.getElementById('load').click()")
    yield 0.05
    rig.picture("loading")
    yield "!document.getElementById('send').disabled"
    yield 0.3
    rig.picture("ready")
    yield 0.2
    for text in ("What is the capital of France?", "List three fruits and say one thing about each."):
        rig.js(f"document.getElementById('say').value = {text!r}; document.getElementById('ask').requestSubmit()")
        yield "document.getElementById('send').textContent === 'Stop'"
        yield "document.getElementById('send').textContent === 'Send'"
        yield 0.3
    rig.picture("answers")
    yield 0.3
    rig.js("document.querySelector('#chat [data-back]').click()")
    yield 0.4

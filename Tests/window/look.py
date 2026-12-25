"""Opens a file, visits every view and takes a picture of each."""
def steps(rig):
    yield "document.querySelector('main.on')"
    yield 0.4
    rig.picture("popup")
    yield 0.2
    rig.js("document.getElementById('inside').click()")
    for tab in ("facts", "template", "tensors", "fields"):
        rig.js(f"document.querySelector('[data-tab={tab}]').click()")
        yield 0.4
        rig.picture("look-" + tab)
        yield 0.2

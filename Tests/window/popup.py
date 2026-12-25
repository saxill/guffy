"""Takes one picture of the popup."""
def steps(rig):
    yield "document.querySelector('main.on')"
    yield 0.6
    rig.picture("popup")
    yield 0.3

# Design

Four rules explain most of the code's shape.

**One shared state.** `main` only starts things up. Windows, outputs, seats and
layouts reach the rest through `Delta.instance`. Nothing imports `main`, and
nothing in `util/` imports `Delta`.

**Listeners record, they never act.** The protocol allows window management
state to be modified only inside a manage sequence, so events set fields and
`manage` turns them into requests.

**Compositor state is edge-triggered.** A request is sent only when its answer
changes, which is why `Window` carries a record of what the compositor has
already been told.

**Layouts know windows and rectangles.** A layout divides an area into boxes
that tile it exactly, and `layouts/rules.zig` turns a box into a content rect.
Gaps and borders are decided in one place, so a second layout inherits them for
free.

## Name

Delta, because river delta.

## License

0BSD. Derived from Isaac Freund & Vladyslav Khardel's `tinywm`.

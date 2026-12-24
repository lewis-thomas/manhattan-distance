# Manhattan Distance

This Odin program counts how many cells in a binary grid are within a given
Manhattan distance of at least one flag. Each horizontal or vertical step costs
one. A flag counts as a cell at distance zero, and overlapping neighborhoods
count each cell only once.

For example, a single flag `F` in the center of a 5 × 5 grid covers **13 cells**
with a threshold of 2. The `+` signs mark the 12 other cells in reach.

```text
. . + . .
. + + + .
+ + F + +
. + + + .
. . + . .
```

## Quick start

Use the Odin compiler and Python 3.10 or later. The Python scripts use only
the standard library. Run these commands from the repository root.

```sh
odin build . -o:speed -out:grid-neighbors-binary
python3 gen_grid_binary.py 1024 1024 0.1 5 example.bin
./grid-neighbors-binary example.bin
```

The generator places 1,048 flags at random on a 1,024 × 1,024 grid and stores
a distance threshold of 5 in `example.bin`. Look for `final count is` in the output.
The count varies with flag placement. The program also reports parsing and
processing times in milliseconds.

## Generate a grid

```sh
python3 gen_grid_binary.py ROWS COLS PERCENTAGE DISTANCE OUTFILE
```

- `ROWS` and `COLS` are positive integers.
- `PERCENTAGE` ranges from 0 to 100. The generator rounds the number of flags
  down to a whole cell. For example, `0.1` means 0.1%.
- `DISTANCE` is a nonnegative integer. At zero, the program counts only flags.
- `OUTFILE` is the binary file to pass to `grid-neighbors-binary`.

## How it works

The program memory-maps the input and processes 32 cells at a time. Each pass
uses bitwise OR to combine the covered cells with four shifted copies. Bit
shifts move the coverage left and right, and reading rows above and below
provides the vertical shifts. Counting set bits in the final pass gives the
number of distinct cells covered.

Workers process strips of rows. Each worker reads extra rows on both sides
so flags across a strip boundary can contribute, then counts only its assigned
rows.

### Logarithmic expansion

The first pass covers a diamond of radius 1 around each flag. Once the radius
is `r`, shifting the whole diamond by `r` cells in each direction fills a
diamond of radius `2r` without gaps. This doubling keeps the number of passes
logarithmic until the step size reaches the 31-cell limit for 32-bit shifts.

The last step shrinks to fit the remaining distance. For example, a threshold
of 10 takes five steps of `1, 1, 2, 4, 2` cells, reaching radii of
`1, 2, 4, 8, 10`. Grids too small or narrow for these jumps use one cell
per pass.

## Binary format

All integers are little-endian. The 20-byte header uses Python's
`struct` format `<IIIQ`.

| Byte offset | Type | Field |
| ---: | --- | --- |
| 0 | `u32` | Distance threshold |
| 4 | `u32` | Number of stored rows |
| 8 | `u32` | Columns, excluding padding |
| 12 | `u64` | Number of flags |

The first row starts at byte 20 and the file ends after the last row. Each
row occupies `stride = ceil((cols + 1) / 32)` words of 32 bits. The reader
requires exactly `20 + 4 * rows * stride` bytes.

Bit 0 of the first word represents the leftmost cell. Unused bits must be zero.
The extra bit in the formula ensures at least one trailing zero per row, so a
32-column grid uses two words per row.

## Tests

```sh
python3 -m unittest -v test_grid_binary.py
```

The tests check the header, flag count, bit positions, trailing bits, and file
size. With Odin on the path, they also build the reader, compare its counts
with direct Manhattan distance calculations, and check that it rejects extra
or missing rows.

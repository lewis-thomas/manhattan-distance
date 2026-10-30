import random
import argparse
import sys
import struct
from array import array

def generate_random_binary_grid(rows, cols, num_positive):
    """
    Pack flags into word-aligned rows with at least one trailing zero bit.

    The header dimensions describe the interior. Every row contains ceil((cols+1)/32)
    words, leaving at least one zero bit after its data. There is also a zero
    padding row at the top and bottom. Bit 0 is the leftmost cell in each word.
    """
    total_cells = rows * cols
    if rows <= 0 or cols <= 0 or not 0 <= num_positive <= total_cells:
        raise ValueError("Expected positive dimensions and a flag count within the grid")

    row_stride = (cols + 1 + 31) // 32
    word_count = (rows + 2) * row_stride
    grid = array("I", [0]) * word_count
    assert grid.itemsize == 4, "Expected 32-bit unsigned array elements"
    chosen_indices = set()

    print(f"Placing {num_positive} flags in a {rows} x {cols} grid with {word_count} stored words...")
    print(f"physically laid out as rows of {row_stride} words with {(row_stride *32) - cols} padding...")

    while len(chosen_indices) < num_positive:
        # Choose from interior cells only, so padding rows and tail bits stay zero.
        random_index = random.randrange(total_cells)
        if random_index in chosen_indices:
            continue
        chosen_indices.add(random_index)

        row, col = divmod(random_index, cols)
        word_index = (row + 1) * row_stride + col // 32
        bit = col % 32
        grid[word_index] |= 1 << bit

    return grid



def main():
    """Main function to parse arguments and run the script."""
    parser = argparse.ArgumentParser(
        description=(
            "Generate a bit-packed binary grid with word-aligned rows, at least "
            "one trailing zero bit per row, and zero rows at the top and bottom. "
            "The <IIIQ header stores the threshold, interior rows, interior columns, "
            "and flag count; the payload contains little-endian u32 words."
        )
    )
    
    parser.add_argument("rows", type=int, help="The number of rows in the grid.")
    parser.add_argument("cols", type=int, help="The number of columns in the grid.")
    parser.add_argument("percentage", type=float, help="The percentage of positive numbers (0-100).")
    parser.add_argument("distanceThreshold", type=int, help="The distance threshold value.")
    parser.add_argument("outfile", type=str, help="The output file name.")

    args = parser.parse_args()

    if args.rows <= 0 or args.cols <= 0:
        print("Error: Grid dimensions must be positive integers.", file=sys.stderr)
        sys.exit(1)

    if not (0 <= args.percentage <= 100):
        print("Error: Percentage must be between 0 and 100.", file=sys.stderr)
        sys.exit(1)
    num_positive = int(args.rows * args.cols * (args.percentage / 100.0))


    print(f"writing to {args.outfile} values {args.distanceThreshold} {args.rows} {args.cols} {num_positive}")
    grid = generate_random_binary_grid(args.rows, args.cols, num_positive)

    with open(args.outfile, "wb") as f:
        f.write(struct.pack(
            "<IIIQ",
            args.distanceThreshold,
            args.rows,
            args.cols,
            num_positive,
        ))
        # array stores native-endian words; the file format is always little-endian.
        if sys.byteorder != "little":
            grid.byteswap()
        grid.tofile(f)

    print(f"Successfully generated grid and saved to {args.outfile}")


if __name__ == "__main__":
    main()


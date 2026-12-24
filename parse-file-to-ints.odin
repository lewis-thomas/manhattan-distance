package main

import "core:slice"
import "core:os"
import "core:fmt"
import "core:mem"
import endian "core:encoding/endian"
import vmem "core:mem/virtual"
import "core:time"
import "core:math/bits"
import "core:thread"
import "core:sync"

THREAD_COUNT :: 10
THREAD_STRIP_SIZE :: 512

Grid_Data :: struct {
	distance_threshold: u32,
    rows : u32,
    cols : u32,
    num_flags : u64,
	data : []u32,
	last_word_mask : u32,
}

Row_Job :: struct {
    next_row: ^int,
	halo: u32,
	grid_data: ^Grid_Data,
	scratch_buffers: [][]u32,
	finished: ^sync.Wait_Group,
	count: u64,
}

main :: proc() {
		grid_data: Grid_Data

        if len(os.args) != 2 {
                fmt.eprintln("usage: neighbors <input-file>")
                return
        }
		fmt.printfln("using %s", os.args[1])
        total_start := time.tick_now()

		buffer, err := vmem.map_file_from_path(os.args[1], {.Read})
		if err != nil {
			fmt.eprintln("could not map input:", err)
			return
		}
		defer vmem.unmap_file(buffer)

		if !parse_file_to_ints(buffer, &grid_data) {
			fmt.eprintln("invalid grid file")
			return
		}

        parse_time := time.tick_now()


		fmt.printfln("parse time %.3f ms", milliseconds_(time.tick_since(total_start)))
		fmt.printfln("grid size words %d", len(grid_data.data))
		if grid_data.num_flags == 0 {
			fmt.println("result: 0")
			return
		}

		result:= expand_grid_log_threaded(&grid_data)
        process_time := time.tick_now()
		fmt.printfln("final count is %d", result)
		fmt.printfln("process time %.3f ms", milliseconds_(time.tick_since(parse_time)))
}

milliseconds_ :: proc(duration: time.Duration) -> f64 {
        return time.duration_microseconds(duration) / 1000.0
}
// The first grid row starts immediately after the 20-byte header.
parse_file_to_ints :: proc(buffer: []byte, grid_data: ^Grid_Data) -> bool {
	if len(buffer) < 20 {
		return false
	}

    grid_data.distance_threshold, _ = endian.get_u32(buffer[0:4],   .Little)
    grid_data.rows, _               = endian.get_u32(buffer[4:8],   .Little)
    grid_data.cols, _               = endian.get_u32(buffer[8:12],  .Little)
    grid_data.num_flags, _          = endian.get_u64(buffer[12:20], .Little)

	valid_lw_bits := grid_data.cols % 32;
	grid_data.last_word_mask = valid_lw_bits == 0 ? max(u32) : (u32(1) << valid_lw_bits) - 1

	stride := (u64(grid_data.cols) + 32) / 32
	expected_bytes := 4 * u64(grid_data.rows) * stride
	if grid_data.rows == 0 || grid_data.cols == 0 ||
	u64(len(buffer) - 20) != expected_bytes {
		return false
	}

	fmt.printfln("distance_threshold %d rows %d cols %d num_flags %d", grid_data.distance_threshold, grid_data.rows, grid_data.cols, grid_data.num_flags)
	grid_data.data = mem.slice_data_cast([]u32, buffer[20:])
	return true
}

expand_grid_log_threaded :: proc(grid_data: ^Grid_Data) -> u64 {
    rows := int(grid_data.rows)
    cols := int(grid_data.cols)
    threshold := grid_data.distance_threshold
    if rows == 0 || cols == 0 {
        return 0
    }
    if threshold == 0 {
        return count_only(grid_data.data, rows, cols)
    }

    // Use the iterative path for shapes the split kernel cannot handle.
    jump_limit := int(min(threshold, 31))
    last_word_bits := (cols - 1) % 32 + 1
    if rows < 2 * jump_limit || cols <= 32 || last_word_bits < jump_limit {
        return expand_grid(grid_data)
    }

    workers := min(max(THREAD_COUNT, 1), rows)
    jobs := make([]Row_Job, workers)
    defer delete(jobs)

    pool: thread.Pool
    thread.pool_init(&pool, context.allocator, workers)
    thread.pool_start(&pool)
    defer thread.pool_destroy(&pool)

    finished: sync.Wait_Group
	stride := (cols + 32) / 32
	halo := min(u32(rows), threshold)

	ring_buffers := build_ring_buffers(threshold, stride, workers)
	defer delete(ring_buffers)
	remaining := ring_buffers

	next_row := 0
	sync.wait_group_add(&finished, workers)
	// we need to loop THREAD_COUNT times initializing each job with its own blue and green scratch pads
	// then each job runs the full expansion over and over in strips until all strips are complete
	for &job, worker in jobs {
		job = Row_Job{
			next_row        = &next_row,
			halo            = halo,
			grid_data       = grid_data,
			scratch_buffers = slice_ring_buffers(
				&remaining, threshold, stride,
			),
			finished        = &finished,
		}
		thread.pool_add_task(&pool, context.allocator, thread_process_strip, &job)
	}

	assert(len(remaining) == 0)
	sync.wait_group_wait(&finished)

	thread.pool_finish(&pool)
	count: u64
	for job in jobs {
		count += job.count
	    delete(job.scratch_buffers)
	}
	return count
}
thread_process_strip :: proc(task: thread.Task) {
    job := cast(^Row_Job)task.data
	defer sync.wait_group_done(job.finished)
	// process all the row strips required by this job summing up their results
	grid := job.grid_data
	rows, cols := int(grid.rows), int(grid.cols)
	stride := (cols + 32) / 32
	halo := int(job.halo)

	for {
		first := sync.atomic_add_explicit(
			job.next_row,
			THREAD_STRIP_SIZE,
			.Relaxed,
		)

		if first >= rows {
			break
		}

		// Strip and halo bounds are zero-based and inclusive.
		last := min(rows, first + THREAD_STRIP_SIZE) - 1

		job.count += u64(expand_ring_strip(
    		grid,
			job.scratch_buffers,
			first, 
			last,
		))
	}
}


expand_ring_strip :: proc(
    grid: ^Grid_Data,
    scratch_buffers: [][]u32,
    first, last: int,
) -> u32 {
	rows := int(grid.rows)
	cols := int(grid.cols)
	stride := (cols + 32) / 32

	count: u32 = 0
	halo := int(grid.distance_threshold) - 1

	start_row := max(first - halo, 0)
	last_row := min(last + halo, int(grid.rows-1))

	if grid.distance_threshold == 1 {
		return u32(expand_grid_once(
			grid.data, nil, grid,
			first, last + 1, true,
		))
	}

	for i := start_row; i <= last + halo; i += 1 {

		if i < rows {
			expand_row(
				ring_row(grid.data, max(0, i - 1), stride),
				ring_row(grid.data, i, stride),
				ring_row(grid.data, min(rows - 1, i + 1), stride),
				ring_row(scratch_buffers[0], i, stride),
				1,
				cols,
				grid.last_word_mask,
				false,
				true
			)
		}

		count += expand_ring_strip_inner(
			grid.distance_threshold,
			grid.last_word_mask,
			scratch_buffers,
			cols, rows, i, stride, first, last,
		)
	}

	return count
}

expand_ring_strip_inner::proc (distance_threshold, last_word_mask :u32,
    scratch_buffers: [][]u32,
	cols, rows, i, stride, first, last: int,
	) -> u32 {
	buffer:=0
	expanded: u32 = 1
	count: u32 = 0


	for src, buffer in scratch_buffers {
		expansion := next_expansion(expanded, distance_threshold)
		expanded += expansion

		row := i - int(expanded - 1)
		halo := int(distance_threshold - expanded)

		if row < max(0, first - halo) ||
		row > min(rows - 1, last + halo) {
			continue
		}

		count_only := expanded == distance_threshold

		count += expand_row_dynamic(
			ring_row(scratch_buffers[buffer], max(0, row - int(expansion)), stride),
			ring_row(scratch_buffers[buffer], row, stride),
			ring_row(scratch_buffers[buffer], min(rows - 1, row + int(expansion)), stride),
			count_only ? nil : ring_row(scratch_buffers[buffer+1], row, stride),
			expansion,
			cols,
			last_word_mask,
			count_only,
		)
	}
	return count;
}

ring_row :: proc(
    buffer: []u32,
    row: int,
    stride: int,
) -> []u32 {
    capacity := len(buffer) / stride
    start := (row % capacity) * stride

    return buffer[start:start + stride]
}
expand_row_dynamic :: proc (
    above_row, current_row, below_row: []u32,
    destination: []u32,
    expansion: u32,
    cols: int,
    last_word_mask: u32,
    count_only: bool,
) -> u32{
			switch expansion {
			case 1: return expand_row_dynamic_count(above_row, current_row, below_row, destination, 1, cols, last_word_mask, count_only)
			case 2: return expand_row_dynamic_count(above_row, current_row, below_row, destination,  2, cols, last_word_mask, count_only)
			case 3: return expand_row_dynamic_count(above_row, current_row, below_row, destination,  3, cols, last_word_mask, count_only)
			case 4: return expand_row_dynamic_count(above_row, current_row, below_row, destination,  4, cols, last_word_mask, count_only)
			case 5: return expand_row_dynamic_count(above_row, current_row, below_row, destination,  5, cols, last_word_mask, count_only)
			case 6: return expand_row_dynamic_count(above_row, current_row, below_row, destination,  6, cols, last_word_mask, count_only)
			case 7: return expand_row_dynamic_count(above_row, current_row, below_row, destination,  7, cols, last_word_mask, count_only)
			case 8: return expand_row_dynamic_count(above_row, current_row, below_row, destination,  8, cols, last_word_mask, count_only)
			case 9: return expand_row_dynamic_count(above_row, current_row, below_row, destination,  9, cols, last_word_mask, count_only)
			case 10: return expand_row_dynamic_count(above_row, current_row, below_row, destination,  10, cols, last_word_mask, count_only)
			case 11: return expand_row_dynamic_count(above_row, current_row, below_row, destination,  11, cols, last_word_mask, count_only)
			case 12: return expand_row_dynamic_count(above_row, current_row, below_row, destination,  12, cols, last_word_mask, count_only)
			case 13: return expand_row_dynamic_count(above_row, current_row, below_row, destination,  13, cols, last_word_mask, count_only)
			case 14: return expand_row_dynamic_count(above_row, current_row, below_row, destination,  14, cols, last_word_mask, count_only)
			case 15: return expand_row_dynamic_count(above_row, current_row, below_row, destination,  15, cols, last_word_mask, count_only)
			case 16: return expand_row_dynamic_count(above_row, current_row, below_row, destination,  16, cols, last_word_mask, count_only)
			case 17: return expand_row_dynamic_count(above_row, current_row, below_row, destination,  17, cols, last_word_mask, count_only)
			case 18: return expand_row_dynamic_count(above_row, current_row, below_row, destination,  18, cols, last_word_mask, count_only)
			case 19: return expand_row_dynamic_count(above_row, current_row, below_row, destination,  19, cols, last_word_mask, count_only)
			case 20: return expand_row_dynamic_count(above_row, current_row, below_row, destination,  20, cols, last_word_mask, count_only)
			case 21: return expand_row_dynamic_count(above_row, current_row, below_row, destination,  21, cols, last_word_mask, count_only)
			case 22: return expand_row_dynamic_count(above_row, current_row, below_row, destination,  22, cols, last_word_mask, count_only)
			case 23: return expand_row_dynamic_count(above_row, current_row, below_row, destination,  23, cols, last_word_mask, count_only)
			case 24: return expand_row_dynamic_count(above_row, current_row, below_row, destination,  24, cols, last_word_mask, count_only)
			case 25: return expand_row_dynamic_count(above_row, current_row, below_row, destination,  25, cols, last_word_mask, count_only)
			case 26: return expand_row_dynamic_count(above_row, current_row, below_row, destination,  26, cols, last_word_mask, count_only)
			case 27: return expand_row_dynamic_count(above_row, current_row, below_row, destination,  27, cols, last_word_mask, count_only)
			case 28: return expand_row_dynamic_count(above_row, current_row, below_row, destination,  28, cols, last_word_mask, count_only)
			case 29: return expand_row_dynamic_count(above_row, current_row, below_row, destination,  29, cols, last_word_mask, count_only)
			case 30: return expand_row_dynamic_count(above_row, current_row, below_row, destination,  30, cols, last_word_mask, count_only)
			case 31: return expand_row_dynamic_count(above_row, current_row, below_row, destination,  31, cols, last_word_mask, count_only)
		}
	return 0
}

expand_row_dynamic_count :: proc(
    above_row, current_row, below_row: []u32,
    destination: []u32,
    $expansion: u32,
    cols: int,
    last_word_mask: u32,
    count_only: bool,
) -> u32 {
	if (count_only) {
		return expand_row(above_row, current_row, below_row, destination, expansion, cols, last_word_mask, true, false)
	}
	else {
		return expand_row(above_row, current_row, below_row, destination, expansion, cols, last_word_mask, false, false)
	}

}
expand_row :: proc(
    above_row, current_row, below_row: []u32,
    destination: []u32,
    $expansion: u32,
    cols: int,
    last_word_mask: u32,
    $COUNT_ONLY: bool,
    $FIRST_EXPANSION: bool,
) -> u32 {
    // Expand one complete row
		last := (cols - 1) / 32
		count: u32 = 0
		last_bit := u32(1) << u32((cols - 1) % 32)
		current := current_row[0]
		
		left_fill := (current & 1) != 0 ? (u32(1) << expansion) - 1 : 0
		from_left := (current << expansion) | left_fill
		from_right := (current >> expansion) | (current_row[1] << (32 - expansion))
		covered := current | from_left | from_right | above_row[0] | below_row[0]
		if (COUNT_ONLY) {
			count += bits.count_ones(covered)		
		} else {
			destination[0] = covered;
		}

		for index : int = 1; index < last; index+=1 {
			current = current_row[index]
			from_left = (current << expansion) | (current_row[index-1] >> (32 - expansion))
			from_right = (current >> expansion) | (current_row[index+1] << (32 - expansion))
			covered = from_left | from_right | above_row[index] | below_row[index]
			if (FIRST_EXPANSION) {
				covered |= current
			}
			if (COUNT_ONLY) {
				count += bits.count_ones(covered)		
			} else {
				destination[index] = covered ;
			}
		}
		current = current_row[last]
		index := last

		from_left = (current << expansion) | (current_row[index-1] >> (32 - expansion))
		edge_fill := (current & last_bit) != 0 ? max(u32) : 0
		tail_fill := edge_fill & ~last_word_mask
		extended_current := current | tail_fill
		from_right = (extended_current >> expansion) | (edge_fill << (32 - expansion))
		covered = (current | from_left | from_right |
				above_row[index] | below_row[index]) & last_word_mask
		if (COUNT_ONLY) {
			count += bits.count_ones(covered)		
		} else {
			destination[index] = covered ;
		}
	return count;
}

thread_expand_strip_log :: proc(
	data_blue: []u32,
	data_green: []u32,
    distance_threshold: u32,
    cols: int,
    last_word_mask: u32,
    first_row, last_row, max_row: u32,
) -> u32 {	

	current, next := data_blue, data_green
	expanded: u32
	expansion: u32 = 1
	count : u32 = 0

	for {
		final_pass := expansion == distance_threshold - expanded

		pass_first, pass_last := u32(0), max_row
		if final_pass {
			pass_first, pass_last = first_row, last_row
		}

		switch expansion {
			case 1: count += thread_expand_log_ct_expansion(current, next, 1, cols, last_word_mask, pass_first, pass_last, max_row, final_pass)
			case 2: count += thread_expand_log_ct_expansion(current, next, 2, cols, last_word_mask, pass_first, pass_last, max_row, final_pass)
			case 3: count += thread_expand_log_ct_expansion(current, next, 3, cols, last_word_mask, pass_first, pass_last, max_row, final_pass)
			case 4: count += thread_expand_log_ct_expansion(current, next, 4, cols, last_word_mask, pass_first, pass_last, max_row, final_pass)
			case 5: count += thread_expand_log_ct_expansion(current, next, 5, cols, last_word_mask, pass_first, pass_last, max_row, final_pass)
			case 6: count += thread_expand_log_ct_expansion(current, next, 6, cols, last_word_mask, pass_first, pass_last, max_row, final_pass)
			case 7: count += thread_expand_log_ct_expansion(current, next, 7, cols, last_word_mask, pass_first, pass_last, max_row, final_pass)
			case 8: count += thread_expand_log_ct_expansion(current, next, 8, cols, last_word_mask, pass_first, pass_last, max_row, final_pass)
			case 9: count += thread_expand_log_ct_expansion(current, next, 9, cols, last_word_mask, pass_first, pass_last, max_row, final_pass)
			case 10: count += thread_expand_log_ct_expansion(current, next, 10, cols, last_word_mask, pass_first, pass_last, max_row, final_pass)
			case 11: count += thread_expand_log_ct_expansion(current, next, 11, cols, last_word_mask, pass_first, pass_last, max_row, final_pass)
			case 12: count += thread_expand_log_ct_expansion(current, next, 12, cols, last_word_mask, pass_first, pass_last, max_row, final_pass)
			case 13: count += thread_expand_log_ct_expansion(current, next, 13, cols, last_word_mask, pass_first, pass_last, max_row, final_pass)
			case 14: count += thread_expand_log_ct_expansion(current, next, 14, cols, last_word_mask, pass_first, pass_last, max_row, final_pass)
			case 15: count += thread_expand_log_ct_expansion(current, next, 15, cols, last_word_mask, pass_first, pass_last, max_row, final_pass)
			case 16: count += thread_expand_log_ct_expansion(current, next, 16, cols, last_word_mask, pass_first, pass_last, max_row, final_pass)
			case 17: count += thread_expand_log_ct_expansion(current, next, 17, cols, last_word_mask, pass_first, pass_last, max_row, final_pass)
			case 18: count += thread_expand_log_ct_expansion(current, next, 18, cols, last_word_mask, pass_first, pass_last, max_row, final_pass)
			case 19: count += thread_expand_log_ct_expansion(current, next, 19, cols, last_word_mask, pass_first, pass_last, max_row, final_pass)
			case 20: count += thread_expand_log_ct_expansion(current, next, 20, cols, last_word_mask, pass_first, pass_last, max_row, final_pass)
			case 21: count += thread_expand_log_ct_expansion(current, next, 21, cols, last_word_mask, pass_first, pass_last, max_row, final_pass)
			case 22: count += thread_expand_log_ct_expansion(current, next, 22, cols, last_word_mask, pass_first, pass_last, max_row, final_pass)
			case 23: count += thread_expand_log_ct_expansion(current, next, 23, cols, last_word_mask, pass_first, pass_last, max_row, final_pass)
			case 24: count += thread_expand_log_ct_expansion(current, next, 24, cols, last_word_mask, pass_first, pass_last, max_row, final_pass)
			case 25: count += thread_expand_log_ct_expansion(current, next, 25, cols, last_word_mask, pass_first, pass_last, max_row, final_pass)
			case 26: count += thread_expand_log_ct_expansion(current, next, 26, cols, last_word_mask, pass_first, pass_last, max_row, final_pass)
			case 27: count += thread_expand_log_ct_expansion(current, next, 27, cols, last_word_mask, pass_first, pass_last, max_row, final_pass)
			case 28: count += thread_expand_log_ct_expansion(current, next, 28, cols, last_word_mask, pass_first, pass_last, max_row, final_pass)
			case 29: count += thread_expand_log_ct_expansion(current, next, 29, cols, last_word_mask, pass_first, pass_last, max_row, final_pass)
			case 30: count += thread_expand_log_ct_expansion(current, next, 30, cols, last_word_mask, pass_first, pass_last, max_row, final_pass)
			case 31: count += thread_expand_log_ct_expansion(current, next, 31, cols, last_word_mask, pass_first, pass_last, max_row, final_pass)
			// Cover the other possible jumps through 31.
		}
		if (final_pass) {
			return count
		}
		current, next = next, current
		expanded += expansion
		expansion = next_expansion(expanded, distance_threshold)
	}
}

build_ring_buffers :: proc(
    distance_threshold: u32,
    stride, workers: int,
) -> []u32 {
    if distance_threshold <= 1 {
        return nil
    }

    buffer_rows := 0
    expanded: u32 = 1

    for expanded < distance_threshold {
        expansion := next_expansion(expanded, distance_threshold)

        buffer_rows += 2 * int(expansion) + 1
        expanded += expansion
    }

    return make([]u32, buffer_rows * stride * workers)
}

// Consume one worker's buffers from data. The caller owns the returned
// slice of descriptors. Each descriptor borrows the original backing storage.
slice_ring_buffers :: proc(data: ^[]u32, distance_threshold: u32, stride: int) -> [][]u32 {
	if distance_threshold <= 1 {
		return nil
	}

	buffer_count := 0
	for expanded: u32 = 1; expanded < distance_threshold; {
		expanded += next_expansion(expanded, distance_threshold)
		buffer_count += 1
	}

	buffers := make([][]u32, buffer_count)
	expanded: u32 = 1
	offset := 0
	for &buffer in buffers {
		expansion := next_expansion(expanded, distance_threshold)
		end := offset + (2 * int(expansion) + 1) * stride
		buffer = data^[offset:end]
		offset = end
		expanded += expansion
	}
	data^ = data^[offset:]
	return buffers
}

next_expansion :: proc (expanded: u32, distance_threshold: u32) -> u32 {
	return min(min(expanded, distance_threshold - expanded), 31)
}

thread_expand_log_ct_expansion :: proc(
    current, next: []u32,
    $expansion: u32,
    cols: int,
    last_word_mask: u32,
    first_row, last_row, max_row: u32,
    do_count: bool,
) -> u32 {
    first, last, local_max := int(first_row), int(last_row), int(max_row)

    if do_count {
        return expand_grid_log2(
            current, nil, expansion, cols, last_word_mask,
            first, last, local_max, true,
        )
    }

    return expand_grid_log2(
        current, next, expansion, cols, last_word_mask,
        first, last, local_max, false,
    )
}

expand_grid_log2 :: proc(
    data, data_next: []u32,
    $expansion: u32,
    cols: int,
    last_word_mask: u32,
    first_row, last_row, max_row: int,
    $COUNT_ONLY: bool,
) -> u32 {
	words_per_row :  int = cols / 32 + (cols % 32 == 0 ? 0 : 1)
	row_stride : int = words_per_row + (cols % 32 == 0 ? 1 : 0) // if last col is full we pad a word
	count : u32 = 0
 	jump := int(expansion)
	top_end := min(last_row, jump - 1)
	if first_row <= top_end {
		count += expand_grid_log2_top(
			data, data_next, expansion, cols, last_word_mask,
			first_row, top_end, max_row, COUNT_ONLY,
		)
	}
	last_bit := u32(1) << ((uint(cols) - 1) % 32)

	for row : int = max(first_row, jump); row <= min(last_row, max_row - jump); row+=1 {
		row_start : int = row * row_stride;
		index := row_start
		current := data[index]

		left_fill := (current & 1) != 0 ? (u32(1) << expansion) - 1 : 0
		from_left := (current << expansion) | left_fill
		from_right := (current >> expansion) | (data[index+1] << (32 - expansion))
		from_up :=  data[index - (row_stride * int(expansion))]
		from_down := data[index + (row_stride * int(expansion))]
		if (COUNT_ONLY) {
			count += (bits.count_ones(current | from_left | from_right | from_up | from_down))		
		} else {
			data_next[index] = current | from_left | from_right | from_up | from_down;
		}

		for word : int = 1; word < words_per_row - 1; word+=1 {
			index = row_start + word
			current = data[index]
			from_left = (current << expansion) | (data[index-1] >> (32 - expansion))
			from_right = (current >> expansion) | (data[index+1] << (32 - expansion))
			from_up =  data[index - (row_stride * int(expansion))]
			from_down = data[index + (row_stride * int(expansion))]
			if (COUNT_ONLY) {
				count += (bits.count_ones(current | from_left | from_right | from_up | from_down))		
			} else {
				data_next[index] = current | from_left | from_right | from_up | from_down;
			}
		}
		index = row_start + words_per_row - 1
		current = data[index]

		from_left = (current << expansion) | (data[index-1] >> (32 - expansion))
		edge_fill := (current & last_bit) != 0 ? max(u32) : 0
		tail_fill := edge_fill & ~last_word_mask
		extended_current := current | tail_fill
		from_right = (extended_current >> expansion) | (edge_fill << (32 - expansion))

		from_up = data[index - row_stride * jump]
		from_down = data[index + (row_stride * int(expansion))]
		if (COUNT_ONLY) {
			count += (bits.count_ones((current | from_left | from_right | from_up | from_down) & last_word_mask))	
		} else {
			data_next[index]= (current | from_left | from_right | from_up | from_down) & last_word_mask
		}
	}

	bottom_start := max(first_row, max_row - jump + 1)
	bottom_end := min(last_row, max_row)

	if bottom_start <= bottom_end {
		count += expand_grid_log2_bottom(
			data, data_next, expansion, cols, last_word_mask,
			bottom_start, bottom_end, max_row, COUNT_ONLY,
		)
	}

	return count;
}

expand_grid_log2_top :: proc (
    data, data_next: []u32,
    $expansion: u32,
    cols: int,
    last_word_mask: u32,
    first_row, last_row, max_row: int,
    $COUNT_ONLY: bool,
) -> u32 {
	words_per_row :  int = cols / 32 + (cols % 32 == 0 ? 0 : 1)
	row_stride : int = words_per_row + (cols % 32 == 0 ? 1 : 0) // if last col is full we pad a word
	count : u32 = 0
	last_bit := u32(1) << ((uint(cols) - 1) % 32)
		
	for row : int = first_row ; row <= last_row; row+=1 {
		row_start : int = row * row_stride;
		index := row_start
		current := data[index]

		left_fill := (current & 1) != 0 ? (u32(1) << expansion) - 1 : 0
		from_left := (current << expansion) | left_fill
		from_right := (current >> expansion) | (data[index+1] << (32 - expansion))
		from_up := data[0]
		from_down := data[index + (row_stride * int(expansion))]
		if (COUNT_ONLY) {
			count += (bits.count_ones((current | from_left | from_right | from_up | from_down)))	
		} else {
			data_next[index]= (current | from_left | from_right | from_up | from_down)
		}

		for word : int = 1; word < words_per_row - 1; word+=1 {
			index = row_start + word
			current = data[index]
			from_left = (current << expansion) | (data[index-1] >> (32 - expansion))
			from_right = (current >> expansion) | (data[index+1] << (32 - expansion))
			from_up = data[word]
			from_down = data[index + (row_stride * int(expansion))]
			if (COUNT_ONLY) {
				count += (bits.count_ones((current | from_left | from_right | from_up | from_down)))	
			} else {
				data_next[index]= (current | from_left | from_right | from_up | from_down)
			}
		}
		index = row_start + words_per_row - 1
		current = data[index]

		from_left = (current << expansion) | (data[index-1] >> (32 - expansion))
		edge_fill := (current & last_bit) != 0 ? max(u32) : 0
		tail_fill := edge_fill & ~last_word_mask
		extended_current := current | tail_fill
		from_right = (extended_current >> expansion) | (edge_fill << (32 - expansion))

		from_up = data[words_per_row - 1]
		from_down = data[index + (row_stride * int(expansion))]
		if (COUNT_ONLY) {
			count += (bits.count_ones((current | from_left | from_right | from_up | from_down) & last_word_mask))	
		} else {
			data_next[index]= (current | from_left | from_right | from_up | from_down) & last_word_mask
		}
	}
	return count;
}

expand_grid_log2_bottom :: proc(
    data, data_next: []u32,
    $expansion: u32,
    cols: int,
    last_word_mask: u32,
    first_row, last_row, max_row: int,
    $COUNT_ONLY: bool,
) -> u32 {
	words_per_row :  int = cols / 32 + (cols % 32 == 0 ? 0 : 1)
	row_stride : int = words_per_row + (cols % 32 == 0 ? 1 : 0) // if last col is full we pad a word
	count : u32 = 0
 	jump := int(expansion)
	last_bit := u32(1) << ((uint(cols) - 1) % 32)
	bottom_base := max_row * row_stride

	for row : int = first_row; row <= last_row; row+=1 {
		row_start : int = row * row_stride;
		index := row_start
		current := data[index]

		left_fill := (current & 1) != 0 ? (u32(1) << expansion) - 1 : 0
		from_left := (current << expansion) | left_fill
		from_right := (current >> expansion) | (data[index+1] << (32 - expansion))
		from_up :=  data[index - (row_stride * int(expansion))]
		from_down := data[bottom_base]
		if (COUNT_ONLY) {
			count += (bits.count_ones((current | from_left | from_right | from_up | from_down)))	
		} else {
			data_next[index]= (current | from_left | from_right | from_up | from_down)
		}
		for word : int = 1; word < words_per_row - 1; word+=1 {
			index = row_start + word
			current = data[index]
			from_left = (current << expansion) | (data[index-1] >> (32 - expansion))
			from_right = (current >> expansion) | (data[index+1] << (32 - expansion))
			from_up =  data[index - (row_stride * int(expansion))]
			from_down = data[bottom_base + word]	
			if (COUNT_ONLY) {
				count += (bits.count_ones((current | from_left | from_right | from_up | from_down)))	
			} else {
				data_next[index]= (current | from_left | from_right | from_up | from_down)
			}
		}
		index = row_start + words_per_row - 1
		current = data[index]

		from_left = (current << expansion) | (data[index-1] >> (32 - expansion))
		edge_fill := (current & last_bit) != 0 ? max(u32) : 0
		tail_fill := edge_fill & ~last_word_mask
		extended_current := current | tail_fill
		from_right = (extended_current >> expansion) | (edge_fill << (32 - expansion))

		from_up = data[index - row_stride * jump]
		from_down = data[words_per_row - 1 + bottom_base]
		if (COUNT_ONLY) {
			count += (bits.count_ones((current | from_left | from_right | from_up | from_down) & last_word_mask))	
		} else {
			data_next[index]= (current | from_left | from_right | from_up | from_down) & last_word_mask
		}
	}
	return count;
}

count_only :: proc(data: []u32, rows: int, cols: int) -> (u64) {
//	col_in_words
	total: u64
	words_per_row :  int = cols / 32 + (cols % 32 == 0 ? 0 : 1)
	row_stride : int = words_per_row + (cols % 32 == 0 ? 1 : 0) // if last col is full we pad a word
	for row in 0..<rows {
		row_start :int = row * row_stride;
		for word :int = 0; word < words_per_row; word+=1 {
			index := row_start + word
			total += u64(bits.count_ones(data[index]))
		}
	}
	return total
}

// Iterative fallback for grids whose dimensions do not support the logarithmic jumps.
// Expand by one cell per pass and count the result during the final pass.
expand_grid :: proc (grid_data: ^Grid_Data) -> (u64) {
	rows := int(grid_data.rows)
	cols := int(grid_data.cols)
	if rows == 0 || cols == 0 {
		return 0
	}

	threshold := int(grid_data.distance_threshold)
	input := grid_data.data
	if threshold == 0 {
		return count_only(input, rows, cols)
	}
	if threshold == 1 {
		return expand_grid_once(input, nil, grid_data, 0, rows, true)
	}

	// Only intermediate passes need a destination. Reuse two buffers for longer runs.
	words := len(input)
	scratch := make([]u32, words * min(threshold - 1, 2))
	defer delete(scratch)

	worker_count := min(max(THREAD_COUNT, 1), rows)
	jobs := make([]Iterative_Row_Job, worker_count)
	defer delete(jobs)

	pool: thread.Pool
	thread.pool_init(&pool, context.allocator, worker_count)
	thread.pool_start(&pool)
	defer thread.pool_destroy(&pool)

	finished: sync.Wait_Group
	for pass in 0..<threshold - 1 {
		start := (pass % 2) * words
		output := scratch[start:start + words]
		sync.wait_group_add(&finished, worker_count)
		for &job, worker in jobs {
			job = Iterative_Row_Job{
				first_row = worker * rows / worker_count,
				end_row   = (worker + 1) * rows / worker_count,
				grid_data = grid_data,
				input     = input,
				output    = output,
				finished  = &finished,
			}
			thread.pool_add_task(
				&pool, context.allocator, thread_expand, &job,
			)
		}

		sync.wait_group_wait(&finished)
		input = output
	}
	thread.pool_finish(&pool)
	return expand_grid_once(input, nil, grid_data, 0, rows, true)
}

Iterative_Row_Job :: struct {
	first_row, end_row: int,
	grid_data: ^Grid_Data,
	input, output: []u32,
	finished: ^sync.Wait_Group,
}

thread_expand :: proc(task: thread.Task) {
	job := cast(^Iterative_Row_Job)task.data
	defer sync.wait_group_done(job.finished)
	expand_grid_once(job.input, job.output, job.grid_data, job.first_row, job.end_row, false)
}

expand_grid_once :: proc(
	data, data_next: []u32,
	grid: ^Grid_Data,
	first_row, end_row: int,
	$COUNT_ONLY: bool,
) -> u64 {
	rows, cols := int(grid.rows), int(grid.cols)
	words_per_row := (cols + 31) / 32
	stride := (cols + 32) / 32
	total: u64

	for row in first_row..<end_row {
		start := row * stride
		// At either edge the current row is already part of the union.
		above := max(0, row - 1) * stride
		below := min(rows - 1, row + 1) * stride
		for word in 0..<words_per_row {
			index := start + word
			current := data[index]
			covered := current | (current << 1) | (current >> 1) | data[above + word] | data[below + word]
			if word > 0 {
				covered |= data[index - 1] >> 31
			}
			if word + 1 < words_per_row {
				covered |= data[index + 1] << 31
			} else {
				covered &= grid.last_word_mask
			}
			when COUNT_ONLY {
				total += u64(bits.count_ones(covered))
			} else {
				data_next[index] = covered
			}
		}
	}
	return total
}

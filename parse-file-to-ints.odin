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

THREAD_COUNT :: 4
THREAD_STRIP_SIZE :: 256

Grid_Data :: struct {
	distance_threshold: u32,
    rows : u32,
    cols : u32,
    num_flags : u64,
	data : []u32,
	last_word_mask : u32,
}

Row_Job :: struct {
    first_row, end_row: int,
	halo: u32,
	grid_data: ^Grid_Data,
	scratch_blue: []u32,
	scratch_green: []u32,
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
//		result:= expand_grid_singlethread_log(&grid_data)
		result:= expand_grid_log_threaded(&grid_data)
        process_time := time.tick_now()
		fmt.printfln("final count is %d", result)
		fmt.printfln("process time %.3f ms", milliseconds_(time.tick_since(parse_time)))
}

milliseconds_ :: proc(duration: time.Duration) -> f64 {
        return time.duration_microseconds(duration) / 1000.0
}
// parse_file reads a threshold followed by a two-dimensional integer array.
// A point is emitted for every non-negative, non-zero grid value.
parse_file_to_ints :: proc(buffer: []byte, grid_data: ^Grid_Data, allocator := context.allocator) -> (bool) {
	//buffer, err := os.read_entire_file(path, allocator)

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
	expected_bytes := 4 * (u64(grid_data.rows) + 2) * stride
	if grid_data.rows == 0 || grid_data.cols == 0 ||
	u64(len(buffer) - 20) != expected_bytes {
		return false
	}

	// short circuit on empty
	if grid_data.num_flags == 0 {
		return true
	}


	fmt.printfln("distance_threshold %d rows %d cols %d num_flags %d", grid_data.distance_threshold, grid_data.rows, grid_data.cols, grid_data.num_flags)
	grid_words := grid_data.rows * grid_data.cols + grid_data.rows * grid_data.cols / 32 > 0 ? 1 : 0 
	//result : []u32 = make(grid_words)
	//grid_data.data := make([dynamic]u32, 0, grid_words, allocator)

	source := mem.slice_data_cast([]u32, buffer[20:])

 	grid_data.data = mem.slice_data_cast([]u32, buffer[20:])
	return true
}
/*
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
    data := &grid_data.data
    expanded: u32
    expansion: u32 = 1
	max_halo := threshold / 2
	slice_size := THREAD_STRIP_SIZE + max_halo
	// allocate one scratch space for blue and green for all threads we can later pass slices 
	scratch:= make([]u32, 2 * THREAD_COUNT * slice_size * grid_data.cols, context.allocator)
	defer delete(scratch)
	strip_start : u32 = 0
    for {
        final_pass := expansion == threshold - expanded
        sync.wait_group_add(&finished, workers)

        for &job, worker in jobs {
            job = Row_Job{
                first_row  = 1 + worker * rows / workers,
                end_row    = (worker + 1) * rows / workers,
                grid_data  = grid_data,
				scratch_blue = scratch[strip_start : slice_size],
				scratch_green = scratch[strip_start + slice_size : strip_start + 2*slice_size],
                finished   = &finished,
                final_pass = final_pass,
            }
			strip_start += 2 * slice_size
            thread.pool_add_task(&pool, context.allocator, thread_expand_log, &job)
        }
        sync.wait_group_wait(&finished)

        if final_pass {
            thread.pool_finish(&pool)
            count: u64
            for job in jobs {
                count += job.count
            }
            return count
        }

        data, data_next = data_next, data
        expanded += expansion
        expansion = min(min(expanded, threshold - expanded), 31)
    }
}
*/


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
	halo : = min(u32(rows), threshold)
	scratch_rows := min(rows, THREAD_STRIP_SIZE + 2 * int(halo)) + 2
	words_per_buffer := scratch_rows * stride

	// allocate one scratch space for blue and green for all threads we can later pass slices 
	scratch := make([]u32, workers * 2 * words_per_buffer)
	defer delete(scratch)

	sync.wait_group_add(&finished, workers)
	// we need to loop THREAD_COUNT times initializing each job with its own blue and green scratch pads
	// then each job runs the full expansion over and over in strips until all strips are complete
	for &job, worker in jobs {
		start := worker * 2 * words_per_buffer 
		mid := start + words_per_buffer

		job = Row_Job{
			first_row     = int(1 + worker * rows / workers),
			end_row       = int((worker + 1) * rows / workers),
			halo          = halo,
			grid_data     = grid_data,
			scratch_blue  = scratch[start:mid],
			scratch_green = scratch[mid:mid + words_per_buffer],
			finished      = &finished,
		}
		thread.pool_add_task(&pool, context.allocator, thread_process_strip, &job)
	}
	sync.wait_group_wait(&finished)

	thread.pool_finish(&pool)
	count: u64
	for job in jobs {
		count += job.count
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

	start_index := min(0, job.first_row - int(job.halo))
	for first := job.first_row; first <= job.end_row; first += THREAD_STRIP_SIZE {
		// copy job.grid_data.data to scratch_blue
		last := min(int(job.end_row), first + THREAD_STRIP_SIZE - 1)
		src_first := max(1, first - halo)
		src_last := min(rows, last + halo)

		local_rows := src_last - src_first + 1
		local_first := first - src_first + 1
		local_last := last - src_first + 1

		copy(job.scratch_blue[stride:(local_rows + 1) * stride],
				grid.data[src_first * stride:(src_last + 1) * stride])

		job.count += u64(thread_expand_strip_log(
    		job.scratch_blue,
			job.scratch_green,
			grid.distance_threshold,
			cols,
			grid.last_word_mask,
			u32(local_first),
			u32(local_last),
			u32(local_rows),
		))
	}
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

		pass_first, pass_last := u32(1), max_row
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
		expansion = min(min(expanded, distance_threshold - expanded), 31)
	}
}

thread_expand_log_ct_expansion :: proc(
    current, next: []u32,
    $expansion: u32,
    cols: int,
    last_word_mask: u32,
    first_row, last_row, max_row: u32,
    do_count: bool,
) -> u32 {
    first, last, rows := int(first_row), int(last_row), int(max_row)

    if do_count {
        return expand_grid_log2(
            current, nil, expansion, cols, last_word_mask,
            first, last, rows, true,
        )
    }

    return expand_grid_log2(
        current, next, expansion, cols, last_word_mask,
        first, last, rows, false,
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
	first_grid_row := 1
	count : u32 = 0
 	jump := int(expansion)
	top_end := min(last_row, jump)
	if first_row <= top_end {
		count += expand_grid_log2_top(
			data, data_next, expansion, cols, last_word_mask,
			first_row, top_end, max_row, COUNT_ONLY,
		)
	}
	last_bit := u32(1) << ((uint(cols) - 1) % 32)

	for row : int = max(first_row, 1 + jump); row <= min(last_row, max_row - jump); row+=1 {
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
	first_grid_row := 1
	count : u32 = 0
	last_bit := u32(1) << ((uint(cols) - 1) % 32)
		
	for row : int = first_row ; row <= last_row; row+=1 {
		row_start : int = row * row_stride;
		index := row_start
		current := data[index]

		left_fill := (current & 1) != 0 ? (u32(1) << expansion) - 1 : 0
		from_left := (current << expansion) | left_fill
		from_right := (current >> expansion) | (data[index+1] << (32 - expansion))
		from_up :=  data[row_stride]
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
			from_up :=  data[word + row_stride]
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

		from_up = data[row_stride + words_per_row - 1]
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
	first_grid_row := 1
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
	for row : int = 1 ; row <= rows; row+=1 {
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
		return expand_and_count(input, rows, cols, grid_data.last_word_mask)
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
				first_row = 1 + worker * rows / worker_count,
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
	return expand_and_count(input, rows, cols, grid_data.last_word_mask)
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
	expand_grid_once(job.input, job.output, int(job.grid_data.cols), job.grid_data.last_word_mask, job.first_row, job.end_row)
}

expand_grid_once :: proc(data: []u32, data_next: []u32, cols: int, last_word_mask: u32, first_row: int, last_row: int) {
//	col_in_words
	words_per_row :  int = cols / 32 + (cols % 32 == 0 ? 0 : 1)
	row_stride : int = words_per_row + (cols % 32 == 0 ? 1 : 0) // if last col is full we pad a word
	for row : int = first_row ; row <= last_row; row+=1 {
		row_start :int = row * row_stride;
		for word :int = 0; word < words_per_row; word+=1 {
			index := row_start + word
			current:= data[index]
			from_left := (current << 1) | (data[index-1] >> 31)
			from_right := (current >> 1) | (data[index+1] << 31)
			from_up := data[index - row_stride]
			from_down := data[index + row_stride]
			data_next[index] = current | from_left | from_right | from_up | from_down;
		}
		data_next[row_start + words_per_row - 1] &= last_word_mask;
	}
}

expand_and_count :: proc(data: []u32, rows: int, cols: int, last_word_mask: u32) -> (u64) {
//	col_in_words
	total: u64
	words_per_row :  int = cols / 32 + (cols % 32 == 0 ? 0 : 1)
	row_stride : int = words_per_row + (cols % 32 == 0 ? 1 : 0) // if last col is full we pad a word
	for row : int = 1 ; row <= rows; row+=1 {
		row_start :int = row * row_stride;
		for word :int = 0; word < words_per_row -1; word+=1 {
			index := row_start + word
			current:= data[index]
			from_left := (current << 1) | (data[index-1] >> 31)
			from_right := (current >> 1) | (data[index+1] << 31)
			from_up := data[index - row_stride]
			from_down := data[index + row_stride]
			total += u64(bits.count_ones(current | from_left | from_right | from_up | from_down))
		}
		index := row_start + words_per_row -1
		current:= data[index]
		from_left := (current << 1) | (data[index-1] >> 31)
		from_right := (current >> 1) | (data[index+1] << 31)
		from_up := data[index - row_stride]
		from_down := data[index + row_stride]
		total += u64(bits.count_ones((current | from_left | from_right | from_up | from_down) & last_word_mask))
	}
	return total
}

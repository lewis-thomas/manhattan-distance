package main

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

Grid_Data :: struct {
	distance_threshold: u32,
    rows : u32,
    cols : u32,
    num_flags : u64,
	data_green : []u32,
	data_blue : []u32,
	last_word_mask : u32,
}

Row_Job :: struct {
    first_row, end_row: int,
	grid_data: ^Grid_Data,
	data : ^[]u32,
	data_next : ^[]u32,
	finished: ^sync.Wait_Group,
	expansion: u32,
	final_pass: bool,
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
        err := parse_file_to_ints(os.args[1], &grid_data)
        parse_time := time.tick_now()


		fmt.printfln("parse time %.3f ms", milliseconds_(time.tick_since(total_start)))
		fmt.printfln("grid size words %d", len(grid_data.data_green))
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
parse_file_to_ints :: proc(path: string, grid_data: ^Grid_Data, allocator := context.allocator) -> (vmem.Map_File_Error) {
	//buffer, err := os.read_entire_file(path, allocator)
    buffer, err := vmem.map_file_from_path(path, {.Read})
	if err != nil {
		return err
	}
	defer vmem.unmap_file(buffer)

    assert(len(buffer) >= 24, "Expected header and at least one grid word")
	if len(buffer) < 24 {
		return nil
	}

    grid_data.distance_threshold, _ = endian.get_u32(buffer[0:4],   .Little)
    grid_data.rows, _               = endian.get_u32(buffer[4:8],   .Little)
    grid_data.cols, _               = endian.get_u32(buffer[8:12],  .Little)
    grid_data.num_flags, _          = endian.get_u64(buffer[12:20], .Little)

	valid_lw_bits := grid_data.cols % 32;
	grid_data.last_word_mask = valid_lw_bits == 0 ? max(u32) : (u32(1) << valid_lw_bits) - 1
	// short circuit on empty
	if grid_data.num_flags == 0 {
		return nil
	}


    fmt.printfln("distance_threshold %d rows %d cols %d num_flags %d", grid_data.distance_threshold, grid_data.rows, grid_data.cols, grid_data.num_flags)
	grid_words := grid_data.rows * grid_data.cols + grid_data.rows * grid_data.cols / 32 > 0 ? 1 : 0 
	//result : []u32 = make(grid_words)
	//grid_data.data := make([dynamic]u32, 0, grid_words, allocator)

	source := mem.slice_data_cast([]u32, buffer[20:])

	// Allocate your buffer and copy all words at once.
	grid_data.data_green = make([]u32, len(source), allocator)
	grid_data.data_blue = make([]u32, len(source), allocator)
	copy(grid_data.data_green, source)

	return nil
}

expand_grid :: proc (grid_data: ^Grid_Data) -> (u64) {
	if (grid_data.distance_threshold == 0) {
		return count_only(grid_data.data_green, int(grid_data.rows), int(grid_data.cols))
	} 

	rows := int(grid_data.rows)
	if rows == 0 {
		return 0
	}
	worker_count := min(max(THREAD_COUNT, 1), rows)

	pool: thread.Pool
	thread.pool_init(&pool, context.allocator, worker_count)
	thread.pool_start(&pool)
	defer thread.pool_destroy(&pool)

	jobs := make([]Row_Job, worker_count)
	defer delete(jobs)

	finished: sync.Wait_Group
	data := &grid_data.data_green
	data_next := &grid_data.data_blue

	for i: int = 0; i < int(grid_data.distance_threshold) - 1; i+=1 {
		sync.wait_group_add(&finished, worker_count)
		for &job, worker in jobs {
			job = Row_Job{
				first_row = 1 + worker * rows / worker_count,
				end_row   = (worker + 1) * rows / worker_count,
				grid_data = grid_data,
				data      = data,
				data_next = data_next,
				finished  = &finished,
			}
			thread.pool_add_task(
				&pool, context.allocator, thread_expand, &job,
			)
		}

		sync.wait_group_wait(&finished)
		swap := data
		data = data_next
		data_next = swap
	}
	thread.pool_finish(&pool)
	return expand_and_count(data^, int(grid_data.rows), int(grid_data.cols), grid_data.last_word_mask)
}

expand_grid_log_threaded :: proc(grid_data: ^Grid_Data) -> u64 {
    rows := int(grid_data.rows)
    cols := int(grid_data.cols)
    threshold := grid_data.distance_threshold
    if rows == 0 || cols == 0 {
        return 0
    }
    if threshold == 0 {
        return count_only(grid_data.data_green, rows, cols)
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
    data := &grid_data.data_green
    data_next := &grid_data.data_blue
    expanded: u32
    expansion: u32 = 1

    for {
        final_pass := expansion == threshold - expanded
        sync.wait_group_add(&finished, workers)

        for &job, worker in jobs {
            job = Row_Job{
                first_row  = 1 + worker * rows / workers,
                end_row    = (worker + 1) * rows / workers,
                grid_data  = grid_data,
                data       = data,
                data_next  = data_next,
                finished   = &finished,
                expansion  = expansion,
                final_pass = final_pass,
            }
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

thread_expand :: proc(task: thread.Task) {
    job := cast(^Row_Job)task.data
	defer sync.wait_group_done(job.finished)
	expand_grid_once(job.data^, job.data_next^, int(job.grid_data.cols), job.grid_data.last_word_mask, job.first_row, job.end_row)
}

thread_expand_log :: proc(task: thread.Task) {
    job := cast(^Row_Job)task.data
    defer sync.wait_group_done(job.finished)

    grid := job.grid_data
    cols, rows := int(grid.cols), int(grid.rows)
    if job.final_pass {
        job.count = expand_grid_log2(
            job.data^, nil, job.expansion, cols, grid.last_word_mask,
            job.first_row, job.end_row, rows, true,
        )
    } else {
        expand_grid_log2(
            job.data^, job.data_next^, job.expansion, cols, grid.last_word_mask,
            job.first_row, job.end_row, rows, false,
        )
    }
}

/*
   flags are packed into word-aligned rows with at least one trailing zero bit.

    The header dimensions describe the interior. Every row contains ceil((cols+1)/32)
    words, leaving at least one zero bit after its data. There is also a zero
    padding row at the top and bottom. Bit 0 is the leftmost cell in each word.
*/	
expand_grid_singlethread :: proc (grid_data: ^Grid_Data) -> (u64) {

	if (grid_data.distance_threshold == 0) {
		return count_only(grid_data.data_green, int(grid_data.rows), int(grid_data.cols))
	} 
	data := &grid_data.data_green
	data_next := &grid_data.data_blue;
	for i: u32 = 0; i < grid_data.distance_threshold - 1; i+=1 {
		expand_grid_once(data^, data_next^, int(grid_data.cols), grid_data.last_word_mask, 1, int(grid_data.rows));
//		for i : u32 =0; i <= grid_data.rows; i+=1 {
//			fmt.printfln("row %d before %032b", i, data[i])
//		}
//		fmt.println("")
//		fmt.println("")
//		for i : u32 =0; i <= grid_data.rows; i+=1 {
//			fmt.printfln("row %d after %032b", i, data_next[i])
//		}
//		fmt.println("")
//		fmt.println("")
//		fmt.printfln("count is %d", expand_and_count(data^, int(grid_data.rows), int(grid_data.cols), grid_data.last_word_mask))
		swap := data
		data = data_next
		data_next = swap
	}
	return expand_and_count(data^, int(grid_data.rows), int(grid_data.cols), grid_data.last_word_mask)
}


expand_grid_singlethread_log :: proc (grid_data: ^Grid_Data) -> (u64) {

	if (grid_data.distance_threshold == 0) {
		return count_only(grid_data.data_green, int(grid_data.rows), int(grid_data.cols))
	} 
	data := &grid_data.data_green
	data_next := &grid_data.data_blue;
	expansion: u32 =1
	count : u64
	expanded : u32 = 0
	for {
		if expansion == grid_data.distance_threshold - expanded {
			count = expand_grid_log2(
				data^, nil, expansion, int(grid_data.cols), grid_data.last_word_mask,
				1, int(grid_data.rows), int(grid_data.rows), true,
			)
			fmt.printfln("count is %d", count)
			return count	
		}
		expand_grid_log2(
			data^, data_next^, expansion, int(grid_data.cols), grid_data.last_word_mask,
			1, int(grid_data.rows), int(grid_data.rows), false,
		)
		swap := data
		data = data_next
		data_next = swap
		expanded += expansion
		expansion = min(min(expanded, grid_data.distance_threshold - expanded), 31)
		fmt.printfln("expansion %d, expanded %d", expansion, expanded)
	}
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

expand_grid_log :: proc(data: []u32, data_next: []u32, expansion: u32, cols: int, last_word_mask: u32, first_row: int, last_row: int, max_row: int) {
	words_per_row :  int = cols / 32 + (cols % 32 == 0 ? 0 : 1)
	row_stride : int = words_per_row + (cols % 32 == 0 ? 1 : 0) // if last col is full we pad a word
	for row : int = first_row; row <= last_row; row+=1 {
		row_start :int = row * row_stride;
		for word :int = 0; word < words_per_row; word+=1 {
			index := row_start + word
			current:= data[index]
			// if we're on the left most edge clamp to the leftmost bit and expand that e.g. for expansion 4 either 1111 or 0
			from_left := (current << expansion) | (word == 0 ? ((current & 1) != 0 ? (u32(1) << expansion) - 1 : 0) : (data[index-1] >> (32 - expansion)))
			// if we're on the right most edge clamp to the rightmost bit and expand that e.g. for expansion 4 either 1111 or 0

			last_word := words_per_row - 1
			last_bit := u32(1) << ((uint(cols) - 1) % 32)

			// Repeat the physical rightmost cell beyond the edge.
			edge_fill := (data[row_start + last_word] & last_bit) != 0 ? max(u32) : 0

			tail_fill := edge_fill & ~last_word_mask

			extended_current := current | (word == last_word ? tail_fill : 0)

			extended_next := word == last_word ? edge_fill : (data[index+1] | (word + 1 == last_word ? tail_fill : 0))

			from_right := (extended_current >> expansion) | (extended_next << (32 - expansion))


				// either expansion rows above, or the first row (assumes 1 padding row)
			from_up := row <= int(expansion) ? data[row_stride + word] : data[index - (row_stride * int(expansion))]
			from_down := row + int(expansion) > max_row ? data[max_row * row_stride + word] : data[index + (row_stride * int(expansion))]
			data_next[index] = current | from_left | from_right | from_up | from_down;
		}
		data_next[row_start + words_per_row - 1] &= last_word_mask;
	}
}

expand_grid_log2 :: proc(
    data, data_next: []u32,
    expansion: u32,
    cols: int,
    last_word_mask: u32,
    first_row, last_row, max_row: int,
    $COUNT_ONLY: bool,
) -> u64 {
	words_per_row :  int = cols / 32 + (cols % 32 == 0 ? 0 : 1)
	row_stride : int = words_per_row + (cols % 32 == 0 ? 1 : 0) // if last col is full we pad a word
	first_grid_row := 1
	count : u64 = 0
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
			count += u64(bits.count_ones(current | from_left | from_right | from_up | from_down))		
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
				count += u64(bits.count_ones(current | from_left | from_right | from_up | from_down))		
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
			count += u64(bits.count_ones((current | from_left | from_right | from_up | from_down) & last_word_mask))	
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
    expansion: u32,
    cols: int,
    last_word_mask: u32,
    first_row, last_row, max_row: int,
    $COUNT_ONLY: bool,
) -> u64 {
	words_per_row :  int = cols / 32 + (cols % 32 == 0 ? 0 : 1)
	row_stride : int = words_per_row + (cols % 32 == 0 ? 1 : 0) // if last col is full we pad a word
	first_grid_row := 1
	count : u64 = 0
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
			count += u64(bits.count_ones((current | from_left | from_right | from_up | from_down)))	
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
				count += u64(bits.count_ones((current | from_left | from_right | from_up | from_down)))	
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
			count += u64(bits.count_ones((current | from_left | from_right | from_up | from_down) & last_word_mask))	
		} else {
			data_next[index]= (current | from_left | from_right | from_up | from_down) & last_word_mask
		}
	}
	return count;
}

expand_grid_log2_bottom :: proc(
    data, data_next: []u32,
    expansion: u32,
    cols: int,
    last_word_mask: u32,
    first_row, last_row, max_row: int,
    $COUNT_ONLY: bool,
) -> u64 {
	words_per_row :  int = cols / 32 + (cols % 32 == 0 ? 0 : 1)
	row_stride : int = words_per_row + (cols % 32 == 0 ? 1 : 0) // if last col is full we pad a word
	first_grid_row := 1
	count : u64 = 0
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
			count += u64(bits.count_ones((current | from_left | from_right | from_up | from_down)))	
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
				count += u64(bits.count_ones((current | from_left | from_right | from_up | from_down)))	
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
			count += u64(bits.count_ones((current | from_left | from_right | from_up | from_down) & last_word_mask))	
		} else {
			data_next[index]= (current | from_left | from_right | from_up | from_down) & last_word_mask
		}
	}
	return count;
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

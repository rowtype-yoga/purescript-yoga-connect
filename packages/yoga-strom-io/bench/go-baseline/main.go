// The same pipelines as Bench.Strom, written the way a Go programmer would without strom:
// channels between goroutines, a semaphore for parallel work. Each case runs 20 times after one
// warm-up, as Bench.Strom does.
package main

import (
	"context"
	"fmt"
	"runtime"
	"sync"
	"time"
)

const rounds = 20

func main() {
	cores := runtime.GOMAXPROCS(0)
	readings := sensorReadings(cores * 500000)
	fmt.Printf("readings: %d\n", len(readings))
	timed("scalar loop", func() float64 { return loopTotal(readings) })
	timed("buffer 16, chunks of 16", func() float64 { return bufferedTotal(readings) })
	timed("buffer 16, cancellable, 16 elements ahead at most", func() float64 { return cancellableBufferedTotal(readings) })
	timed("merge of two, chunks of 16", func() float64 { return mergedTotal(readings) })
	timed("merge of two, cancellable", func() float64 { return cancellableMergedTotal(readings) })
	timed("mapPar 8 over 20000", func() float64 { return mapParTotal(20000) })
	timed("mapPar 8, cancellable, results streamed in order", func() float64 { return cancellableMapParTotal(20000) })
}

func sensorReadings(count int) []float64 {
	readings := make([]float64, count)
	for i := range readings {
		readings[i] = float64(i%1000) * 0.5
	}
	return readings
}

func calibrated(reading float64) float64 { return reading * 1.19 }

func loopTotal(readings []float64) float64 {
	total := 0.0
	for _, reading := range readings {
		total += calibrated(reading)
	}
	return total
}

// produceChunks sends the readings in chunks of 16 into the channel, then closes it if asked.
func produceChunks(readings []float64, chunks chan<- []float64) {
	for start := 0; start < len(readings); start += 16 {
		end := min(start+16, len(readings))
		chunk := make([]float64, end-start)
		copy(chunk, readings[start:end])
		chunks <- chunk
	}
}

// One goroutine reads ahead by one chunk of 16 while the reader adds up.
func bufferedTotal(readings []float64) float64 {
	chunks := make(chan []float64, 1)
	go func() {
		produceChunks(readings, chunks)
		close(chunks)
	}()
	total := 0.0
	for chunk := range chunks {
		for _, reading := range chunk {
			total += calibrated(reading)
		}
	}
	return total
}

// Two producers hand chunks of 16 to one reader through a channel with room for 16 chunks, as
// strom's merge reads ahead.
func mergedTotal(readings []float64) float64 {
	chunks := make(chan []float64, 16)
	half := len(readings) / 2
	var producers sync.WaitGroup
	producers.Add(2)
	for _, part := range [][]float64{readings[:half], readings[:half]} {
		go func() {
			defer producers.Done()
			produceChunks(part, chunks)
		}()
	}
	go func() {
		producers.Wait()
		close(chunks)
	}()
	total := 0.0
	for chunk := range chunks {
		for _, reading := range chunk {
			total += calibrated(reading)
		}
	}
	return total
}

// What strom promises for buffer 16: the reader can stop it at any time through a context, and at
// most 16 readings are read ahead, so chunks of 8 go one at a time through an unbuffered channel.
func cancellableBufferedTotal(readings []float64) float64 {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	chunks := make(chan []float64)
	go func() {
		defer close(chunks)
		produceChunksUntilDone(ctx, readings, 8, chunks)
	}()
	return totalUntilDone(ctx, chunks)
}

// mergedTotal, stoppable through a context like strom's merge.
func cancellableMergedTotal(readings []float64) float64 {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	chunks := make(chan []float64, 16)
	half := len(readings) / 2
	var producers sync.WaitGroup
	producers.Add(2)
	for _, part := range [][]float64{readings[:half], readings[:half]} {
		go func() {
			defer producers.Done()
			produceChunksUntilDone(ctx, part, 16, chunks)
		}()
	}
	go func() {
		producers.Wait()
		close(chunks)
	}()
	return totalUntilDone(ctx, chunks)
}

func produceChunksUntilDone(ctx context.Context, readings []float64, size int, chunks chan<- []float64) {
	for start := 0; start < len(readings); start += size {
		end := min(start+size, len(readings))
		chunk := make([]float64, end-start)
		copy(chunk, readings[start:end])
		select {
		case chunks <- chunk:
		case <-ctx.Done():
			return
		}
	}
}

func totalUntilDone(ctx context.Context, chunks <-chan []float64) float64 {
	total := 0.0
	for {
		select {
		case chunk, open := <-chunks:
			if !open {
				return total
			}
			for _, reading := range chunk {
				total += calibrated(reading)
			}
		case <-ctx.Done():
			return total
		}
	}
}

// A goroutine per element, at most 8 at once, results in order.
func mapParTotal(count int) float64 {
	results := make([]float64, count)
	permits := make(chan struct{}, 8)
	var workers sync.WaitGroup
	for index := range count {
		permits <- struct{}{}
		workers.Add(1)
		go func() {
			defer func() { <-permits; workers.Done() }()
			results[index] = float64(index) * 1.19
		}()
	}
	workers.Wait()
	total := 0.0
	for _, result := range results {
		total += result
	}
	return total
}

// A goroutine per element, at most 8 at once, stoppable through a context: each element's
// result is a one-value channel, handed over in order by a goroutine of their own at most 8
// ahead of the reader, who sums them as they come, as strom's mapPar does.
func cancellableMapParTotal(count int) float64 {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	permits := make(chan struct{}, 8)
	promises := make(chan chan float64, 8)
	var workers sync.WaitGroup
	go func() {
		defer close(promises)
		for index := range count {
			select {
			case permits <- struct{}{}:
			case <-ctx.Done():
				return
			}
			promise := make(chan float64, 1)
			workers.Add(1)
			go func() {
				defer func() { <-permits; workers.Done() }()
				promise <- float64(index) * 1.19
			}()
			select {
			case promises <- promise:
			case <-ctx.Done():
				return
			}
		}
	}()
	total := 0.0
	for promise := range promises {
		select {
		case result := <-promise:
			total += result
		case <-ctx.Done():
			return total
		}
	}
	workers.Wait()
	return total
}

func timed(name string, computation func() float64) {
	computation()
	started := time.Now()
	total := 0.0
	for range rounds {
		total = computation()
	}
	perRun := float64(time.Since(started).Microseconds()) / 1000 / rounds
	fmt.Printf("%s: %.2f ms a run, total %.1f\n", name, perRun, total)
}

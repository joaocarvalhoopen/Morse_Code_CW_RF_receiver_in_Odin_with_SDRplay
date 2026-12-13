.PHONY: all debug run run_sim run_windowed test selftest test-cw clean

BIN = cw_morse_code_receiver.exe

all:
	odin build cw_morse_code_receiver -out:$(BIN) -o:speed -microarch:native -lto:thin

debug:
	odin build cw_morse_code_receiver -out:$(BIN) -debug

run: all
	./$(BIN)

run_sim: all
	./$(BIN) -sim

run_windowed: all
	./$(BIN) -windowed -sim

test: selftest

test-cw:
	odin test cw_morse_code_receiver -o:speed -microarch:native -define:ODIN_TEST_THREADS=1

selftest: all
	./$(BIN) -selftest

clean:
	rm -f ./$(BIN)

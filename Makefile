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

selftest: all
	./$(BIN) -selftest

clean:
	rm -f ./$(BIN)

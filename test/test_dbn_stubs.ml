module _ = Jsonx.Dbn

external dbn_int : string -> int64 option = "test_dbn_int"
external dbn_rows_finish_unaligned : int -> bool = "test_dbn_rows_finish_unaligned"

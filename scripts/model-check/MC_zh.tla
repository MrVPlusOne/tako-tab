---- MODULE MC_zh ----
EXTENDS SuggestionSession
\* Chinese: no spaces; "H" starts a word, "h" continues it, "," is a clause comma.
ZhVocab == {<<"H">>, <<"h">>, <<",">>}
ZhTypeChars == {"H", "h"}
ZhInit == <<"H">>
\* The underlined and inserted range follows the same unit boundary even without spaces.
ASSUME /\ Chunk(<<"H", "h", ",", "H">>) = <<"H", "h">>
       /\ Chunk(<<"a", "b", "H", "h">>) = <<"a", "b">>
       /\ Chunk(<<",", "a", "b", "H">>) = <<",", "a", "b">>
====

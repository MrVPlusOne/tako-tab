---- MODULE MC_zh ----
EXTENDS SuggestionSession
\* Chinese: no spaces; "H" starts a word, "h" continues it, "," is a clause comma.
ZhVocab == {<<"H">>, <<"h">>, <<",">>}
ZhTypeChars == {"H", "h"}
ZhInit == <<"H">>
====

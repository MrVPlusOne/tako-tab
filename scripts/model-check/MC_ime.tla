---- MODULE MC_ime ----
EXTENDS SuggestionSession
\* English typed through a Chinese input method after Chinese text: letters compose; Return
\* commits them as English, Space picks a Chinese candidate.
ImeVocab == {<<" ", "a">>, <<"a">>, <<"H">>}
ImeTypeChars == {"a", " "}
ImeInit == <<"H">>
====

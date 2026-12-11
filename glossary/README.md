# glossary/

Kodama keeps one name glossary per series here (`<series>.json`): how each character's name is spelled
and pronounced, the series' aliases and its translation style. The engine creates and updates these files
as you dub and fix names; they are your own data and are not part of the repository (`.gitignore`
excludes `glossary/*.json`).

The folder may be empty: the engine starts a new glossary the first time it sees a series.
A release build of the app keeps its glossaries in its own data folder instead.

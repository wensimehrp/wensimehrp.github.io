#import "../mod.typ": *
#show: wstemplate.with(
  title: "Paiagram 1: Abandoning ECS",
  description: "Commands? No. We have immutable data structures.",
  created: datetime(year: 2026, month: 11, day: 30),
  tags: ("rust", "paiagram"),
  author: jeremy-gao,
)

_This post is part of the series of dev diaries about Paiagram, an application for creating and
visualizing transport timetables. Visit #elink("https://paiagram.com") to try out the app!_

All editors have a "world", which is the centralized storage of the current editing state. A text
editor's world would be the current text edit buffer. Paiagram's world is the trips, routes, nodes,
and intervals that construct the transit network. The most difficult part during development was
designing a world model that satisfies all the following:

- is fast.
- is lightweight, even when I need to use it across multiple threads.
- can be (de)serialized via #link("https://docs.rs/serde/latest/serde/")[serde].
- supports undo and redo.
- supports extensions.
- supports multiuser collaboration.

These are the reasons why I used immutable data structures. Before discussing them, I want to first
talk about a few design patterns that I tried in Paiagram, and why I eventually abandoned them.

= ECSes Are Not That Convenient

#let soa-footnote = footnote[
  The most common way to store some data is _array of structures_, or AoS for short. It is the
  reverse of _structure of arrays_. The idea of AoS is to store data inside a big vector, and each
  datum#footnote[Do we even use this word?] would be a structure containing some fields:

  ```rust
  struct MyDatum {
      foo: f64,           // 8 bytes
      bar: bool,          // 1 byte
      baz: Vec<BlaBlaBla> // Vec itself is 24 bytes on a 64-bit machine
  }

  /// The storage for all MyDatum
  struct Data(Vec<MyDatum>);

  // and when the app wants to access it...
  let data = Data(..);
  let datum_index = 50; // arbitrary number
  let datum: &MyDatum = &data.0[datum_index];
  ```

  Because of alignments and other issues, the overall size of MyDatum would be bigger than 8 bytes +
  1 byte + 24 bytes = 33 bytes. On my machine, Rust would insert 7 extra bytes and make it 40 bytes
  in total. Data alignment is more complicated than what I've covered here. For more details, check
  out #link("https://en.wikipedia.org/wiki/Data_structure_alignment")[this article] on Wikipedia.

  SoA reverses this design. Instead of storing _structures_ in _arrays_, SoA instead stores _arrays_
  in _structures_:

  ```rust
  struct Data {
      foo: Vec<f64>,
      bar: Vec<bool>,
      baz: Vec<Vec<BlaBlaBla>>,
  }

  // and when the app wants to access it...
  let data = Data {..};
  let datum_index = 50; // arbitrary number
  let foo: &f64            = &data.foo[datum_index];
  let bar: &bool           = &data.bar[datum_index];
  let baz: &Vec<BlaBlaBla> = &data.baz[datum_index];

  // we can even resemble the structure afterwards
  struct MyDatum<'a> {
      foo: &'a f64, // we use &'a f64 instead of f64 for demonstration purposes only
      bar: &'a bool,
      baz: &'a Vec<BlaBlaBla>
  }

  let my_datum = MyDatum { foo, bar, baz };
  // and pass my_datum into something that needs to process all three fields...
  ```

  Each piece of data is stored directly against each other in RAM, which leaves no space for
  padding.

  SoA is widely used in game engines because many procedures in a game tend to access the same type
  of data and process them in batches. However, this paradigm did not work with Paiagram. Continue
  in the post to find out why :-).
]

I set "high performance" as one of the main goals for the world model. At a first glance, the _SoA_
paradigm, or _structure of arrays_#soa-footnote, seemed like a good choice. It was also the reason
why I chose Bevy ECS, or Entity--Component--System, as it uses SoA under the hood. I even mentioned
bevy as "the magic trick that makes everything run faster" in the #link(<paiagram-0-with-bevy>)[
  previous blog post], and that was simply incorrect.

An ECS separates the app and its data into _entities_, _components_, and _systems_. Entities are
individuals that carry different components; components are simply the data in the program; systems
are procedures that operate on components. A system may add or remove a component to or from an
entity, or mutate a component on an entity.

The ECS paradigm is best when the app frequently accesses homogeneous data and processes them in
batches. While this is true for many types of games, as they tend to share similar components across
different entities, Paiagram processes individual datums#footnote[Do we use this word?] and accesses
them via IDs most of the time. Furthermore, each group of entities in Paiagram carries its unique
set of data. It obviously wouldn't make sense for a map to have a trip schedule component, and that
same thing repeating on every single group makes ECS awkward to use.

There are more pitfalls to Bevy's ECS:

- Bevy's entities are not ordered in memory.
- Each query to the ECS requires many `.unwrap()`s to get the underlying data, or at least early
  returns. _Their type can't be guaranteed by the Type system since each piece of data (trip,
  station, route, notes, etc.) shares the same Key type (Entity)_. #footnote[
    I tried using #link(
      "https://docs.rs/moonshine-core/latest/moonshine_core/#-moonshine-kind",
    )[`moonshine-kind`] to wrap my entities, but it was an extremely erroneous approach.
  ]. This leads to many annoying type-check passes.
- Undo/Redo becomes tedious as it is impossible to insert an old Entity into the World.
- Bevy is a game engine, not a library. Bevy introduces much hidden bloat.

#let bevy-ftn = footnote[
  #let aba = link("https://en.wikipedia.org/wiki/ABA_problem")[ABA problem]
  #let bevy-ent = link("https://docs.rs/bevy_ecs/0.20.1/src/bevy_ecs/entity/mod.rs.html#424")[The
    `Entity` type in Bevy]
  Bevy's internal design is more complicated than what I've covered here. Inside Bevy, different
  entities with the same types of components are grouped into the same _archetype_; the underlying
  storage for each component can be either an #link(
    "https://docs.rs/bevy/latest/bevy/prelude/derive.Component.html",
  )[array or a hash map]; #bevy-ent is composed of `EntityIndex` and `EntityGeneration` to prevent
  the #aba. Since I've only used Bevy for three months, I can't make any guarantees that what I have
  here is 100% accurate. You may chcek out https://bevy.org for more information on the engine's
  internal design.
]

So ECS didn't work for me. However, SoA has these theoretical benefits, so I should be able to use
SoA without ECS right?

= A Custom SoA World

SoA only works well with direct numerical indices, i.e. `usize`, `u32`, and `u64`. This is not an
issue for Bevy and its ECS, since it's possible to directly query the components attached to an
entity by indexing the ECS world using `Entity` #bevy-ftn. I still liked the SoA structure after
removing Bevy mainly because of its _theoretical_ benefits, so I came up with this:

```rust
struct TripCollection {
    indexes: HashMap<TripKey, usize>,
    keys: Vec<TripKey>,
    // our ordinary data section
    names: Vec<String>,
    schedules: Vec<TripSchedule>,
    service_classes: Vec<Option<ServiceClassKey>>,
    // ... more fields if I want to add them
}

struct TripBorrow<'a> {
    name: &'a String,
    schedule: &'a TripSchedule,
    service_class: &'a Option<ServiceClassKey>
}
```

The `indexes` field makes the collection indexable:

```rust
impl TripCollection {
    fn get<'a>(&'a self, key: &TripKey) -> Option<TripBorrow<'a>> {
        self.indexes.get(key).map(|&idx| TripBorrow {
            name:          &self.names[idx],
            schedule:      &self.schedules[idx],
            service_class: &self.service_classes[idx],
        })
    }
}
```

... and the `keys` field makes the collection iterable:

```rust
impl TripCollection {
    fn iter<'a>(&'a self) -> impl Iterator<Item = (TripKey, TripBorrow<'a>)> {
        (0..self.keys.len()).map(|idx| (
            self.keys[idx],
            TripBorrow {
                name:          &self.names[idx],
                schedule:      &self.schedules[idx],
                service_class: &self.service_classes[idx],
            }
        ))
    }
}
```

However, the trips in `TripCollection` aren't ordered. This structure also makes parallelism
somewhat difficult, unless I wrap the `HashMap` and `Vec`s in `Arc`... It works, but it was hard to
change or interact with.

Let's leave the world structure behind and look at how IDs are generated instead. Spoiler: I used a
different approach, and it solved all six of my requirements simultaneously.

= Persistent Keys

We have a world. The world has some data. For the sake of convenience, it's better to let the user
take a _reference_ to the data instead of giving the user the data themselves. Thus, we can use some
IDs to reference the data. But how to design the ID?

These are the requirements:
- The ID should be small.
- The ID should be independent of the properties assigned to the item, i.e., don't use names as IDs.
- Multiple clients need to work at the same time, thus the IDs must not collide.

We can start with a strictly incremental counter deployed on a central server, which would act as a
registry that stores how many keys we have issued so far. In this setting, each client would request
a new key each time they want to insert something. However, multiple clients will race against each
other simply to generate new keys, which leads to significant lags.

The solution is to use an ID that can be generated based on resources that are available in each
client, instead of some centralized authority. I chose the combination of timestamp in
centiseconds + client order + local counter over random entropy (e.g. UUID v4) because it provides
some practical benefits:

- Keys can be ordered based on their timestamp. New keys' bit representation is generally larger
  than that of old keys.
- It does not rely on a local random number generator #footnote[
    To be frank, using a timestamp actually introduces more problems. In theory, this schema
    generates zero colliding IDs within its range; however, a client's internal timestamp might leap
    backwards, which means it might collide with an existing ID. I haven't run into such problems
    yet, and they are quite rare in general. Yet, they are definitely more common than RNG
    collisions.
  ].

#figure(
  caption: [Paiagram's Key gen scheme. Out of the 64 available bits, the timestamp uses 42 bits; the
    client ID uses 6 bits; the local counter uses 16 bits.],
  html.div(class: "w-fit mx-auto", html.frame[
    #let w = .5cm
    #set text(fill: white, weight: "bold")
    #grid(
      fill: white,
      stroke: 1pt + white,
      inset: .5em,
      columns: (w,) * 16,
      align: center + horizon,
      rows: (w,) * 4,
      grid.cell(colspan: 6, fill: red)[Timestamp],
      ..range(42 - 6).map(_ => grid.cell(fill: red)[]),
      grid.cell(colspan: 6, fill: blue)[Client ID],
      grid.cell(colspan: 6, fill: navy)[Counter],
      ..range(16 - 6).map(_ => grid.cell(fill: navy)[]),
    )
  ]),
)

This way, there would be 65k available IDs each centisecond. The downside of it is if the client
runs out of IDs for this centisecond, it would have to wait until the next centisecond -- which is
not a problem for our scale at all! In fact, this is the exact method Twitter #footnote[I like the
  word Twitter. You know, 树林子大了什么鸟都有.] used to generate #link(
  "https://en.wikipedia.org/wiki/Snowflake_ID",
)[unique IDs] for their posts.

= Command and Conquer

The user may perform some actions in the editor, maybe revert them, and do some other stuff. Thus,
we can make each action a command that changes the world, such as shifting the departure time of a
trip.

Traditional models, such as the one #link("https://doc.qt.io/qt-6/qundocommand.html")[used by Qt],
require `undo` and `redo` on every command. My initial idea was to map each command to a
countercommand. For example, the countercommand of `AddTrain` would be `RemoveTrain`, and the
countercommand of `ShiftTripTime` would be itself. This way, instead of writing `undo` and `redo`,
we can simply only have `act` on a command.

#figure(caption: [Paiagram's Old Command System])[```rust
enum Command {
    AddTrain(..),
    RemoveTrain(..),
    ShiftTripTime(..),
    // A macro that contains many commands
    // In reality it is better to use Box<[Command]> to avoid accidential pushes
    Macro(Vec<Command>)
}

impl Command {
    // `act` consumes the command and modifies the world.
    // in this case E is some generic error type
    fn act(self, world: &mut World) -> Result<Command, E> {
        use Command::*;
        match self {
            // The reverse of adding a train is removing a train
            AddTrain(..)      => Ok(RemoveTrain(..)),
            // The reverse of removing a train is adding a train
            RemoveTrain(..)   => Ok(AddTrain(..)),
            // The reverse of shifting a trip's time is still shifting a
            // trip's time... but negative. Of course there are overflow stuff,
            // but we don't care about them. Let it be a bug and stay.
            ShiftTripTime(..) => Ok(ShiftTripTime(..)),
            // big brother
            Macro(inner)      => Ok(
                // this code doesn't work,
                // but it basically walks over each command in the macro,
                // recursively applies each command to the world,
                // collects them,
                // and reverses the order of each command in the macro.
                inner.into_iter()
                    .map(|cmd| cmd.act(world))
                    .rev()
                    .collect::<Vec<_>>()
            )
        }
    }
}
```]

The command pattern works particularly well, and doesn't require an extra `undo` method. Any extra
components simply take a reference to the world and return a single `Command`, thanks to the
`Command::Macro` variant. The app then produces a countercommand when committing a command, and that
countercommand would be pushed into an undo stack.

But Paiagram grows and gets complicated, and manually wiring each command to a countercommand
introduces _a lot_ of bugs. There are more drawbacks to commands in general:

- The countercommand must store cached data accordingly, which sometimes leads to interesting
  results. For example, removing a station might result in a giant macro that includes one
  `InsertStation` and fifty `InsertTrip`s.
- Some command variant might be huge. Though this could be solved by wrapping the variant in a `Box`
  smart pointer. Commands don't need to be fast anyway.
- Changing the internal representation of one command means rewriting the mapping logic and changing
  another command's internals. A lot of the logic is already available somewhere else in the
  codebase, and the command system is just duplicating it.

So, could there be a way to account all edits without having to list each edit individually?

= Immutable Data Structures

#let imbl-ftn = footnote[See more details at https://docs.rs/imbl]

I found immutable data structures the solution for undos and redos.

Immutable data structures are data structures which can be copied and modified efficiently without
altering the original #imbl-ftn. The simplest example of an immutable data structure might be a cons
list:

#html.div(class: "mx-auto w-fit")[_IMAGE TODO, I will draw it myself_]

== OrdMap

#let complexity-ftn = footnote[Like Rust's ```rust std::collections::BTreeMap```, most operations on
  `OrdMap` is $O(log n)$. However, most operations on `imbl`'s `HashMap` are not $O(1)$, instead
  they are also $O(log n)$ as they were implemented as trees.

  But we don't really need to care about the complexity of data structures for Paiagram's data
  sizes...
]

Paiagram uses the `OrdMap` data structure from the crate #link("https://docs.rs/imbl")[`imbl`],
which is implemented using a B+Tree. `OrdMap` and `imbl`'s `HashMap` both provide some generic
key--value storage #complexity-ftn. Accessing values stored in a `HashMap` is sometimes faster than
`OrdMap`, but each key--value pair stored in OrdMap is always ordered (hence the name "Ord" Map),
and this behaviour is more predictable than hashes. Additionally, because snowflake IDs start with
timestamps, the pairs in the map are sorted based on the key's creation time.
#footnote[
  So this is a Rust course eh?

  This section is for people who don't know ownership. If you are already comfortable with
  ownership, feel free to skip this footnote.

  _DISCLAIMER: I am not a professional Rust programmer, thus the following may contain errors._

  Ownership is a bit of a complicated topic, and in order to understand the reason why OrdMap is
  useful it is important to understand how ownership work. While #link(
    "https://doc.rust-lang.org/book/ch04-01-what-is-ownership.html",
  )[the official documentation] has a thorough explanation on it, relevant to our situation, a
  variable may _own_ or _borrow_ a piece of data. It is usually easier to work with _owned_ data
  instead of _borrowed_ data, as owned data tends to have fewer lifetime issues. A full ownership of
  a variable on a data usually implies the following:

  - The variable that owns the data can _read_ the data.
  - The variable that owns the data can _mutate_ the data.
  - The variable that owns the data can _transfer the ownership_, which includes destroying the
    data. _Transferring data to a black hole._

  And we can use the duck test on immutable data structures. Paiagram uses `OrdMap` (which will be
  discussed in the next chapter). Say that there's a variable `x` that _holds_ an `OrdMap`:

  - Can `x` read the data from the structure? Sure it can.
  - Can `x` mutate the data? It can by doing the following:
    - Creating a new clone of the data.
    - Modifying the clone and letting itself point to the new clone.
  - Can `x` transfer the ownership to another variable? Sure it can.

  #html.div(class: "mx-auto w-fit")[_IMAGE TODO, I will draw it myself_]

  `OrdMap`, as well as many other data structures, behaves just like a standard `Vec` or `HashMap`
  in terms of ownership.

  In reality, the computer won't know when to clear each node, so each node carries a reference
  counter. The counter shows how many datums #footnote[This is getting weirder.] still hold a
  reference to the cons node. When the counter reaches 0, i.e., no datum references the cons node,
  the computer frees up the memory occupied by the node. Of course, a cons list is not enough for
  Paiagram.

  Using such data structures makes some function signatures extremely simple: instead of having to
  take a reference (immutable or mutable), any APIs that need to interact with the world can simply
  _consume_ the world and take ownership:


  ```rust
  // before
  fn expensive_calc(world: &mut World) {
      // oh... I can't send this to another thread unless I clone it or wrap it in Arc
  }

  // after
  fn expensive_calc(world: World) {
      // This is better; we still have to call .clone() somewhere,
      // but it is cheap as everything is shared!
  }
  ```

  It feels like a little deterministic garbage collector #emoji.face.beam.
]

= Trunk

A common reason why apps run slow is they put every single task in one thread, including UI, IO, and
other sorts of random calculations, such as calculating cache and updating the world. Though UI and
IO are separate topics of their own.

`OrdMap` is thread safe. This means different procedures running on different threads can logically
own their distinct copy of the world, while still sharing data and saving RAM.

Let's say the user runs an extension that changes something in the world. The extension could take a
long time to run, so we'd have to run it in a separate thread with its own (shared) copy of the
world. The app now has to merge the changes into the main world after the extension finishes
running. But where? Unfortunately, the answer would be the main thread, as merging the world on any
thread other than the main thread would introduce significant synchronization problems, and
potentially destroy the world.

If the merge is not performed on the main thread, then the main thread might dispatch a new task
just before the world on the main thread gets replaced by the merged world. Since the worker thread
gets a copy of the main thread, the solution would be to send what's changed back to the main
thread... Well we actually don't. Serialization is a big headache #emoji.face.frown #footnote[
  We will have to serialize the difference for multiuser collaboration though, as they come in and
  out through network requests. I wonder if it would be a good idea to just serialize the data
  coming back from our local procedures, though. This way we can use the same functions for handling
  data coming from a worker thread and data coming from the network.
  ```rust
  enum Difference {..}
  fn main_loop() {
      rx.recv_iter().chain(network_rx.recv_iter()).fold(world, handle_diff);
  }
  ```
  But we can also do this (see the next section in the post about the diff API for details).
  ```rust
  enum Difference<'a> {..}
  fn gen_difference_from_two_worlds((w1, w2): (World, World)) -> impl Iterator<Item = Diff(..)>;
  fn main_loop() {
      // we always get Difference<'static> from network_rx
      // maybe even merge undo and redo in the same function
      // as they are fundamentally just differences
      rx.recv_iter()
          .map(gen_difference_from_two_worlds)
          .chain(network_rx.recv_iter())
          .fold(world, handle_diff);
  }
  ```
  Different layer of abstraction basically.
].

#html.div(class: "mx-auto w-fit")[_IMAGE TODO, I will draw it myself_]

#let btreeset-diff-impl = {
  "https://doc.rust-lang.org/stable/std/collections/"
  "struct.BTreeSet.html#method.symmetric_difference"
}

#let diff-api-link = link(
  "https://docs.rs/imbl/latest/imbl/struct.GenericOrdMap.html#method.diff",
)[`diff` API]

#let btreeset-diff-impl-ftn = footnote[See the #link(btreeset-diff-impl)[implementation] of
  ```rust BTreeSet::symmetric_difference``` in the Rust standard library.]

Instead, Paiagram sends both the initial world received by the worker thread and the updated world
back to the main thread. The #diff-api-link returns an iterator that outputs the difference between
two `OrdMap`s. Normally, doing so would walk through each pair in both maps #btreeset-diff-impl-ftn.
However, if two `OrdMap`s already share most of their contents, the iterator can simply compare the
pointers of their subtrees; if two subtrees have the same address, their contents must be the same.

Although we must merge world states in the main thread, it is possible to parallelize this process,
as the world is composed of several independent `OrdMap`s. Unfortunately, it is impossible to
prevent all state desyncs, and Paiagram simply lets the latest difference overwrite existing data in
such cases.

== History

I liked history classes in middle school. I also like the way history is managed with immutable data
structures.

Because the entire world is a set of immutable `OrdMap`s, each time the user performs an action, the
app simply clones the current world and stores it in the history stack. Because each edit only
changes a limited number of fields, and common structures are shared between `OrdMap`s, the cost of
each historical snapshot becomes negligible. Every time the user hits redo, the app can simply swap
the current world state with the previous historical state. #footnote[
  Some single-file #strike[vibecoded] HTML editors also create snapshots for the world and store
  them in a history stack... However they do this through `JSON.stringify` and `JSON.parse`. Umm I
  believe there should be a better way to store the history other than storing the entire history in
  a string right? Like have you guys heard of CRDTs? I know modern browsers are quite fast at
  parsing JSON but what if your app gets very large? If a user stores a large image, how do you
  serialize a `Uint8Array`? Base64 encoding? Oh I forgot the fact that you guys like SVGs so much
  and there sure wouldn't be a case when we need to store images.

  But to be fair, it's fine to use those nasty JSON methods for the scale of the problem those
  editors are trying to solve...

  _DISCLAIMER: I don't really know what a CRDT is. From what I know it sounds like a flexible
  JSON-like structure that shares history between copies. I might give it a try in the future._
].

Pretty cool right? Except Paiagram won't do that anymore.

In the future, each undo and redo will be implemented as a
```rust (PrevWorld, WorldWithEditApplied)``` tuple. We can process undos and redos the same way we
process data coming from another thread and from the network. This way, not only can we simplify the
code, we can also prevent further desyncs.

= One Year of Paiagram

So that pretty much wraps up the main architectural changes in Paiagram since June. I found
immutable data structures to be the only working solution for Paiagram's case. It is also a great
solution. Of course, there is a lot more that I didn't cover in this post. I implemented most of the
UX features before June. They probably deserve their separate blog post.

I created the first commit on Nov. 4, 2025 PT. Over the last 12 months, I've made all kinds of
changes to the app; though my focus sometimes shifted. I took many detours, including learning Typst
HTML export, making a custom documentation framework, and building more sites ---#footnote[Em dash
  inserted by human. It's just a piece of punctuation.] these will be covered in a separate post.

I don't have much experience in writing large apps, nor am I familiar with Rust itself. At the end
of the day, I am only a first-year in CS. Still, I enjoyed building, failing, and learning new stuff
in the process.

Thank you for reading my blog post. You can proceed to the footnotes section for some random
thoughts.

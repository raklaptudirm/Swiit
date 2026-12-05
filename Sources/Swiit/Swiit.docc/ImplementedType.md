# ``Swiit/ImplementedType``

What a host says of a type it offers scripts: its symbol, and the members with the Swift that runs when a
script uses them.

## Overview

An ``ImplementedType`` is a ``Symbol/Nominal`` plus a list of ``ImplementedSymbol`` members. A generator writes
one for each type a Swift module defines for scripts; a host writes one by hand for a type the generator did not
describe. For a Swift value type, ``BridgedType`` writes it from key paths and method references, so each member's
types are the compiler's. Hand it to ``Interpreter/register(_:)-(ImplementedType)``, which gives back the
``TypeRef`` that names the type.

A protocol of Swift's is one too, made with ``init(protocol:inheriting:requirements:members:)``. Its members are
what it asks of the types that conform to it, written with ``ImplementedSymbol/requirement(_:)`` and
``ImplementedSymbol/associatedType(_:summary:constraints:)``, and what its extensions give them, written with
``ImplementedSymbol/defaultImplementation(_:)``. Nothing of its own runs: a call reaches the member of the value
it is made on. Scripts conform to it, extend it and are generic over it as over a protocol they declare; a script's
type that conforms writes what the protocol asks and has no default for.

## Topics

### Making one

- ``init(name:members:)``
- ``init(protocol:inheriting:requirements:members:)``
- ``BridgedType``

### What scripts see

- ``symbol``
- ``name``
- ``genericParameters``
- ``conformances``

### What runs

- ``members``
- ``ImplementedSymbol``

### Registering it

- ``Interpreter/register(_:)-(ImplementedType)``

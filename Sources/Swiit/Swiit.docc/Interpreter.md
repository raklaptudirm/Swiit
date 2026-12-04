# ``Swiit/Interpreter``

## Topics

### Creating an interpreter

- ``init(host:limits:)``
- ``host-swift.property``
- ``Host``
- ``Limits``

### Evaluating and checking source

- ``evaluate(_:limits:onValue:onError:completion:)-670lm``
- ``evaluate(_:limits:onValue:onError:completion:)-8o86u``
- ``check(_:)``
- ``Declarations``
- ``cancel()``
- ``checkForStop()``
- ``cancellation``
- ``Cancellation``

### Registering functions, types, globals and macros

- ``register(_:)-(ImplementedSymbol)``
- ``register(_:)-(BridgedType<T>)``
- ``register(_:)-(E.Type)``
- ``register(record:)``
- ``register(_:labels:throwing:_:)-(_,_,_,(Argument)->Result)``
- ``register(_:labels:throwing:_:)-(_,_,_,(Argument)->Void)``
- ``register(constant:type:_:)``
- ``register(computed:type:_:)``
- ``removeGlobal(named:)``
- ``register(_:)-(ExpressionMacro)``
- ``declare(_:bodies:)``
- ``subscript(_:)``

### Calling script functions

- ``call(_:with:)``
- ``call(_:on:arguments:)``
- ``make(_:arguments:)``

### Looking up symbols and types

A type's members, a type reference's declaration and a candidate list's overload are asked of ``TypeExpression``, ``TypeRef`` and a sequence of ``Symbol/Callable``.

- ``globals(named:)``
- ``types``
- ``typeExpression(of:)``
- ``typeExpression(ofExpression:)``
- ``highlighting(_:)``
- ``Highlight``

### Converting values and text

- ``converted(_:to:)``
- ``value(forMember:of:)``
- ``description(of:debug:)``

### Tasks, waiting and stopping

- ``startTask(state:_:)``
- ``join(_:)``
- ``cancelAndJoinTasks()``
- ``whileWaiting(_:)``
- ``whileWaiting(wake:_:)``
- ``whileWaitingForInput(_:)``
- ``taskState``
- ``cancellation``
- ``checkForStop()``
- ``file``

//
//  OAGClosure.cpp
//  OpenAttributeGraphCxx

#include <OpenAttributeGraph/OAGClosure.h>

extern "C" void *swift_retain(void *object);
extern "C" void swift_release(void *object);

OAGClosureStorage OAGRetainClosure(void (*thunk)(void *context OAG_SWIFT_CONTEXT) OAG_SWIFT_CC(swift), void *context) {
    swift_retain(context);
    return {reinterpret_cast<const void *>(thunk), context};
}

void OAGReleaseClosure(OAGClosureStorage closure) {
    swift_release(const_cast<void *>(closure.context));
}

//
//  OAGWeakAttribute.cpp
//  OpenAttributeGraphCxx

#include <OpenAttributeGraph/OAGWeakAttribute.h>

// Implemented with the attributes (OAGAttribute.cpp).
bool OAGAttributeExists(OAGAttribute attribute);
OAGValue OAGAttributeReadValue(OAGAttribute attribute, OAGValueOptions options, OAGTypeID type, bool weak);

OAGWeakAttribute OAGCreateWeakAttribute(OAGAttribute attribute) {
    return {{attribute == 0 ? OAGAttributeNil : attribute, 0}};
}

OAGAttribute OAGWeakAttributeGetAttribute(OAGWeakAttribute weakAttribute) {
    // Swift's default WeakAttribute() uses raw identifier zero as an empty
    // sentinel, while AnyAttribute.nil has its own encoded value.
    const OAGAttribute attribute = weakAttribute._details.identifier;
    // Identifiers are never reused, so one that is gone stays gone.
    return attribute != 0 && OAGAttributeExists(attribute) ? attribute : OAGAttributeNil;
}

OAGWeakValue OAGGraphGetWeakValue(OAGWeakAttribute weakAttribute, OAGValueOptions options, OAGTypeID type) {
    const OAGValue value = OAGAttributeReadValue(weakAttribute._details.identifier, options, type, true);
    return {value.value, value.flags};
}

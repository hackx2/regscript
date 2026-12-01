package regscript.utils;

import haxe.ds.Vector;

final class Tools {
    /** as the name suggests... this function returns an empty vector **/
    public static inline function EMPTY_VEC<T>():Vector<T> {
        return new Vector<T>(0);
    }
}
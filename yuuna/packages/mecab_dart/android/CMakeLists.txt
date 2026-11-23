cmake_minimum_required(VERSION 3.22.1)
project(mecab_dart LANGUAGES CXX)

add_library( mecab_dart

             # Sets the library as a shared library.
             SHARED

             # Provides a relative path to your source file(s).
             ../ios/Classes/char_property.cpp 
             ../ios/Classes/eval.cpp
             ../ios/Classes/nbest_generator.cpp
             ../ios/Classes/tokenizer.cpp
             ../ios/Classes/connector.cpp
             ../ios/Classes/iconv_utils.cpp
             ../ios/Classes/param.cpp
             ../ios/Classes/utils.cpp
             ../ios/Classes/context_id.cpp
             ../ios/Classes/libmecab.cpp
             ../ios/Classes/string_buffer.cpp
             ../ios/Classes/viterbi.cpp
             ../ios/Classes/dictionary.cpp
             ../ios/Classes/dart_ffi.cpp
             ../ios/Classes/tagger.cpp
             ../ios/Classes/writer.cpp
             )

# The upstream MeCab sources use syntax removed in C++17.
set_target_properties(mecab_dart PROPERTIES CXX_STANDARD 14 CXX_STANDARD_REQUIRED YES)

# Share file-backed dictionaries instead of allocating a heap copy per engine.
target_compile_definitions(mecab_dart PRIVATE HAVE_MMAP=1 HAVE_SYS_MMAN_H=1)

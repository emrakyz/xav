# CXX, AR, CXXFLAGS & LDFLAGS from build.sh
VSHIP := -std=c++17 -DNDEBUG -I include -DVSHIP_VERSION_MAJOR=5 -DVSHIP_VERSION_MINOR=1 -DVSHIP_VERSION_MINORMINOR=0
CUDAFLAGS := -D_GLIBCXX_DO_NOT_USE_BUILTIN_TRAITS -U__cpp_structured_bindings -Xcompiler -Wno-builtin-macro-redefined
VULKANFLAGS := -Wno-ignored-attributes -Wno-unused-variable -Wno-nullability-completeness -Wno-unused-private-field -I "$(VULKAN_SDK)/include"

.PHONY: buildcuda buildvulkan

buildcuda:
	nvcc -x cu src/VshipLib.cpp -ccbin $(CXX) -allow-unsupported-compiler -O3 $(VSHIP) $(CUDAFLAGS) -arch=native --use_fast_math --extra-device-vectorization $(addprefix -Xcompiler ,$(CXXFLAGS)) -lib -o libvship.a

buildvulkan:
	$(CXX) src/Vulkan/spvFileToCppHeader.cpp $(VSHIP) $(CXXFLAGS) $(LDFLAGS) -o shaderEmbedder
	./shaderEmbedder libvshipSpvShaders include/libvshipSpvShaders.hpp
	rm shaderEmbedder
	$(CXX) -c src/VshipLib.cpp -DVULKANBUILD $(VSHIP) $(CXXFLAGS) $(VULKANFLAGS) -o vship.o
	$(AR) rcs libvship.a vship.o
	rm vship.o

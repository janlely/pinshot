import sys
import cv2
import numpy as np

def find_best_overlap_pixel_diff(img1, img2, min_overlap_ratio=0.3, fg_weight=5.0, bg_weight=0.2, diff_thresh=5):
    """
    优化版像素差异匹配：放大非背景差异。
    - 用二值化分离前景
    - 加权 MAE，忽略微小差异
    """
    gray1 = cv2.cvtColor(img1, cv2.COLOR_BGR2GRAY) if len(img1.shape) == 3 else img1
    gray2 = cv2.cvtColor(img2, cv2.COLOR_BGR2GRAY) if len(img2.shape) == 3 else img2

    h1, w = gray1.shape
    h2, _ = gray2.shape

    # 自动二值化生成前景掩码
    _, binary1 = cv2.threshold(gray1, 0, 255, cv2.THRESH_BINARY_INV + cv2.THRESH_OTSU)
    _, binary2 = cv2.threshold(gray2, 0, 255, cv2.THRESH_BINARY_INV + cv2.THRESH_OTSU)

    min_overlap = int(min(h1, h2) * min_overlap_ratio)
    max_overlap = min(h1, h2) - 10

    if max_overlap < min_overlap:
        return 0

    best_overlap = 0
    best_diff = float('inf')

    print(f"搜索重叠范围: {max_overlap} ~ {min_overlap} 像素")

    for overlap in range(max_overlap, min_overlap - 1, -1):
        bottom1 = gray1[-overlap:, :]
        top2 = gray2[:overlap, :]

        # 前景掩码（取两个的或，确保覆盖文字）
        mask = cv2.bitwise_or(binary1[-overlap:, :], binary2[:overlap, :]) > 0

        # 计算绝对差异
        abs_diff = np.abs(bottom1 - top2)

        # 忽略微小差异
        abs_diff[abs_diff < diff_thresh] = 0

        # 加权：前景高权重，背景低权重
        fg_diff = abs_diff[mask]
        bg_diff = abs_diff[~mask]

        weighted_diff = (np.mean(fg_diff) * fg_weight * len(fg_diff) + np.mean(bg_diff) * bg_weight * len(bg_diff)) / (len(fg_diff) + len(bg_diff) + 1e-8)

        print(f"  测试重叠 {overlap:4d} 像素 → 加权像素差异 {weighted_diff:.2f}")

        if weighted_diff < best_diff:
            best_diff = weighted_diff
            best_overlap = overlap

    print(f"最佳重叠: {best_overlap} 像素 (加权差异 ≈ {best_diff:.2f})")
    return best_overlap


def stitch_two_images(img1, img2):
    overlap = find_best_overlap_pixel_diff(img1, img2)
    if overlap >= int(min(img1.shape[0], img2.shape[0]) * 0.3):
        print(f"采用重叠 {overlap} 像素拼接")
        stitched = np.vstack((img1[:-overlap, :], img2))
    else:
        print("重叠不足30%，直接连接")
        stitched = np.vstack((img1, img2))
    return stitched

def stitch_multiple_images(images):
    if not images:
        return None
    result = images[0].copy()
    print(f"初始图片高度: {result.shape[0]}")
    for i in range(1, len(images)):
        print(f"\n=== 拼接第 {i+1} 张图片 ===")
        result = stitch_two_images(result, images[i])
        print(f"当前结果高度: {result.shape[0]}")
    return result

if __name__ == "__main__":
    if len(sys.argv) < 3:
        print("用法: python pixel_diff_stitch.py img1.png img2.png [img3.png ...] output.png")
        sys.exit(1)

    input_files = sys.argv[1:-1]
    output_file = sys.argv[-1]

    print(f"加载 {len(input_files)} 张图片...")

    images = []
    for file in input_files:
        img = cv2.imread(file)
        if img is None:
            print(f"错误: 无法读取 {file}")
            sys.exit(1)
        images.append(img)
        print(f"加载 {file} → 分辨率 {img.shape}")

    final_image = stitch_multiple_images(images)

    if final_image is not None:
        cv2.imwrite(output_file, final_image)
        print(f"\n拼接完成！保存为: {output_file}")
        print(f"最终图片尺寸: {final_image.shape}")
    else:
        print("拼接失败")
```
tab: 行投影+特征匹配混合
```python
import sys
import cv2
import numpy as np

# ====================== 行投影核心函数 ======================

def compute_row_projection(binary_img):
    """
    计算行投影向量（每行非背景像素比例）
    """
    proj = np.sum(binary_img == 255, axis=1).astype(np.float32)
    if proj.max() > 0:
        proj /= proj.max()
    return proj

def calculate_entropy(proj):
    """
    使用标准差作为复杂度指标（归一化）
    """
    if proj.max() == 0:
        return 0.0
    std = np.std(proj)
    normalized_complexity = min(std / 0.5, 1.0)
    return normalized_complexity

def count_autocorrelation_peaks(proj, threshold=0.8, min_distance=20):
    """
    计算自相关周期峰数量（排除中心峰）
    """
    if len(proj) < 10:
        return 0
    autocorr = np.correlate(proj, proj, mode='full')
    autocorr = autocorr[autocorr.size // 2:]
    autocorr /= autocorr[0] + 1e-8
    peaks = np.where(autocorr > threshold)[0]
    peaks = peaks[peaks > 0]
    if len(peaks) == 0:
        return 0
    filtered = [peaks[0]]
    for p in peaks[1:]:
        if p - filtered[-1] >= min_distance:
            filtered.append(p)
    return len(filtered)

def calculate_blank_ratio(gray_img, blank_thresh=240):
    blank_pixels = np.sum(gray_img > blank_thresh)
    return blank_pixels / gray_img.size

def detect_keypoints_density(gray_img, max_kp=500):
    orb = cv2.ORB_create(nfeatures=max_kp)
    kp = orb.detect(gray_img, None)
    return len(kp) * 1000 / gray_img.size if gray_img.size > 0 else 0

# ====================== 行投影拼接 ======================

def find_best_overlap_row_projection(img1, img2):
    gray1 = cv2.cvtColor(img1, cv2.COLOR_BGR2GRAY) if len(img1.shape) == 3 else img1
    gray2 = cv2.cvtColor(img2, cv2.COLOR_BGR2GRAY) if len(img2.shape) == 3 else img2
    _, binary1 = cv2.threshold(gray1, 0, 255, cv2.THRESH_BINARY_INV + cv2.THRESH_OTSU)
    _, binary2 = cv2.threshold(gray2, 0, 255, cv2.THRESH_BINARY_INV + cv2.THRESH_OTSU)
    
    proj1 = compute_row_projection(binary1)
    proj2 = compute_row_projection(binary2)
    
    h1, h2 = proj1.shape[0], proj2.shape[0]
    max_overlap = int(min(h1, h2) * 0.8)
    min_overlap = 50
    if max_overlap < min_overlap:
        return 0

    best_overlap = 0
    best_score = -1

    for overlap in range(max_overlap, min_overlap - 1, -1):
        vec1 = proj1[-overlap:]
        vec2 = proj2[:overlap]
        dot = np.dot(vec1, vec2)
        norm1 = np.linalg.norm(vec1) + 1e-8
        norm2 = np.linalg.norm(vec2) + 1e-8
        similarity = dot / (norm1 * norm2)
        score = similarity * overlap
        if score > best_score:
            best_score = score
            best_overlap = overlap

    print(f"[行投影] 最佳重叠: {best_overlap} 像素")
    return best_overlap

def stitch_with_row_projection(img1, img2):
    overlap = find_best_overlap_row_projection(img1, img2)
    if overlap >= 50:
        print(f"[行投影] 使用 {overlap} 像素重叠拼接")
        return np.vstack((img1[:-overlap, :], img2))
    else:
        print("[行投影] 重叠不足，直接连接")
        return np.vstack((img1, img2))

# ====================== OpenCV Stitcher ======================

def stitch_with_opencv(images):
    # 先试 SCANS 模式（适合文档/截图）
    stitcher = cv2.Stitcher_create(cv2.Stitcher_SCANS)
    status, stitched = stitcher.stitch(images)
    if status == cv2.Stitcher_OK:
        print("[Stitcher] SCANS 模式成功")
        return stitched
    
    # 再试 PANORAMA 模式 + 降低阈值
    stitcher = cv2.Stitcher_create(cv2.Stitcher_PANORAMA)
    stitcher.setPanoConfidenceThresh(0.1)
    status, stitched = stitcher.stitch(images)
    if status == cv2.Stitcher_OK:
        print("[Stitcher] PANORAMA 模式成功")
        return stitched
    
    print(f"[Stitcher] 失败 (状态码: {status})")
    return None

# ====================== 场景打分（基于 row_score.py） ======================

def scene_suitability_score(img1, img2):
    gray1 = cv2.cvtColor(img1, cv2.COLOR_BGR2GRAY) if len(img1.shape) == 3 else img1
    gray2 = cv2.cvtColor(img2, cv2.COLOR_BGR2GRAY) if len(img2.shape) == 3 else img2
    gray1 = cv2.GaussianBlur(gray1, (3, 3), 1.0)
    gray2 = cv2.GaussianBlur(gray2, (3, 3), 1.0)
    
    _, binary1 = cv2.threshold(gray1, 0, 255, cv2.THRESH_BINARY_INV + cv2.THRESH_OTSU)
    _, binary2 = cv2.threshold(gray2, 0, 255, cv2.THRESH_BINARY_INV + cv2.THRESH_OTSU)
    
    proj1 = compute_row_projection(binary1)
    proj2 = compute_row_projection(binary2)
    
    entropy_avg = (calculate_entropy(proj1) + calculate_entropy(proj2)) / 2
    blank_ratio_avg = (calculate_blank_ratio(gray1) + calculate_blank_ratio(gray2)) / 2
    peak_count_avg = (count_autocorrelation_peaks(proj1) + count_autocorrelation_peaks(proj2)) / 2
    kp_density_avg = (detect_keypoints_density(gray1) + detect_keypoints_density(gray2)) / 2
    
    score = (
        0.25 * (1 - entropy_avg) +
        0.25 * blank_ratio_avg +
        0.15 * max(0, 1 - peak_count_avg / 6) +
        0.35 * max(0, 1 - kp_density_avg / 5)
    )
    
    print("\n=== 场景指标 ===")
    print(f"平均投影复杂度: {entropy_avg:.3f}")
    print(f"平均空白比例: {blank_ratio_avg:.3f}")
    print(f"平均周期峰数量: {peak_count_avg:.2f}")
    print(f"平均关键点密度: {kp_density_avg:.2f}")
    print(f"适合行投影的分数: {score:.3f}")
    
    return score

# ====================== 主拼接流程 ======================

def hybrid_stitch(images):
    result = images[0].copy()
    print(f"初始图像尺寸: {result.shape}")
    
    for i in range(1, len(images)):
        curr = images[i]
        print(f"\n=== 拼接第 {i+1}/{len(images)} 张图像 ===")
        
        score = scene_suitability_score(result, curr)
        
        if score > 0.6:
            print("→ 选择 行投影算法")
            result = stitch_with_row_projection(result, curr)
        else:
            print("→ 选择 OpenCV Stitcher")
            stitched = stitch_with_opencv([result, curr])
            if stitched is not None:
                result = stitched
            else:
                print("Stitcher 失败 → 回退到行投影算法")
                result = stitch_with_row_projection(result, curr)
        
        print(f"当前结果尺寸: {result.shape}")
    
    return result

# ====================== 程序入口 ======================

if __name__ == "__main__":
    if len(sys.argv) < 3:
        print("用法: python hybrid_stitch.py img1.png img2.png [img3.png ...] output.png")
        sys.exit(1)
    
    input_files = sys.argv[1:-1]
    output_file = sys.argv[-1]
    
    print(f"加载 {len(input_files)} 张图片...")
    images = []
    for file in input_files:
        img = cv2.imread(file)
        if img is None:
            print(f"错误: 无法加载 {file}")
            sys.exit(1)
        images.append(img)
        print(f"加载 {file} → {img.shape}")
    
    final_image = hybrid_stitch(images)
    
    if final_image is not None:
        cv2.imwrite(output_file, final_image)
        print(f"\n拼接完成！保存至: {output_file}")
        print(f"最终尺寸: {final_image.shape}")
    else:
        print("拼接失败")
